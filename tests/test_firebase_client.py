#!/usr/bin/env python3
"""Build 91 Firebase client tests.

Mirrors the pure logic in App/ZSFirebase.m (Firestore Value encode/decode
and the config gate decision) and round-trips it, plus source assertions
for the hard constraints (empty config, no ban UI, no SDK, no gradients,
REQUEST_TIME transforms, CFBundleVersion stays 307).

Run: python3 tests/test_firebase_client.py
"""
import base64
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
FAILURES = []


def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        FAILURES.append(name)


# --- mirror of ZSFBEncodeValue / ZSFBDecodeValue ---
def encode(v):
    if v is None:
        return {"nullValue": None}
    if isinstance(v, bool):  # before int: bool is an int subclass
        return {"booleanValue": v}
    if isinstance(v, str):
        return {"stringValue": v}
    if isinstance(v, int):
        return {"integerValue": str(v)}
    if isinstance(v, float):
        return {"doubleValue": v}
    if isinstance(v, bytes):
        return {"bytesValue": base64.b64encode(v).decode()}
    if isinstance(v, list):
        return {"arrayValue": {"values": [encode(x) for x in v]}}
    if isinstance(v, dict):
        return {"mapValue": {"fields": {k: encode(x) for k, x in v.items()}}}
    raise TypeError(v)


def decode(v):
    if "stringValue" in v:
        return v["stringValue"]
    if "booleanValue" in v:
        return v["booleanValue"]
    if "integerValue" in v:
        return int(v["integerValue"])
    if "doubleValue" in v:
        d = v["doubleValue"]
        return float(d) if isinstance(d, str) else d
    if "bytesValue" in v:
        return base64.b64decode(v["bytesValue"])
    if "arrayValue" in v:
        return [decode(x) for x in v["arrayValue"].get("values", [])]
    if "mapValue" in v:
        return {k: decode(x) for k, x in v["mapValue"].get("fields", {}).items()}
    return None


samples = [
    None, True, False, "", "بلاغ مشكلة", 0, 307, -5, 2**62, 1.5,
    b"\x00\x01\xff", [], [1, "a", True, None],
    {"maintenance": True, "minBuild": 308, "flags": {"x": False, "y": "z"}},
    {"values": {"ZSAccentColorRGBA": [0.1, 0.2, 0.3, 1.0],
                "StudioLanguage": "ar", "ZSAppearanceMode": 1}},
]
for i, sample in enumerate(samples):
    check(f"value round-trip #{i} {type(sample).__name__}",
          decode(encode(sample)) == sample)

# bool must not encode as integer (the CFBoolean check in ObjC)
check("bool encodes as booleanValue", encode(True) == {"booleanValue": True})
check("int encodes as integerValue string", encode(307) == {"integerValue": "307"})
check("doubleValue string forms decode",
      decode({"doubleValue": "Infinity"}) == float("inf"))

# --- mirror of ZSFBDecisionForConfig ---
NONE, MAINT, FORCED = 0, 1, 2


def decision(config, build, admin):
    if config is None:
        return NONE
    if config.get("maintenance") and not admin:
        return MAINT
    if config.get("minBuild", 0) > build:
        return FORCED
    return NONE


cases = [
    (None, 307, False, NONE, "no config fail-open"),
    ({}, 307, False, NONE, "empty config fail-open"),
    ({"maintenance": True}, 307, False, MAINT, "maintenance blocks user"),
    ({"maintenance": True}, 307, True, NONE, "admin bypasses maintenance"),
    ({"maintenance": True, "minBuild": 400}, 307, True, FORCED,
     "admin still forced by minBuild"),
    ({"minBuild": 308}, 307, False, FORCED, "minBuild above current forces"),
    ({"minBuild": 307}, 307, False, NONE, "minBuild equal is fine"),
    ({"minBuild": 0, "latestBuild": 400}, 307, False, NONE,
     "latestBuild alone never gates"),
    ({"maintenance": False, "minBuild": 100}, 307, False, NONE, "normal config"),
]
for cfg, build, admin, want, name in cases:
    check(f"decision: {name}", decision(cfg, build, admin) == want)

# --- source assertions ---
fb = (ROOT / "App/ZSFirebase.m").read_text()
admin = (ROOT / "App/ZSAdmin.m").read_text()
account = (ROOT / "App/ZSAccount.m").read_text()
main = (ROOT / "App/main.m").read_text()
build = (ROOT / "scripts/build.py").read_text()
rules = (ROOT / "firestore.rules").read_text()

check("no Firebase SDK import", "FirebaseCore" not in fb + admin
      and "@import Firebase" not in fb + admin)
check("REST endpoints used",
      "identitytoolkit.googleapis.com" in fb
      and "firestore.googleapis.com" in fb
      and "securetoken.googleapis.com" in fb)
check("REQUEST_TIME transforms", "REQUEST_TIME" in fb and ":commit" in fb)
check("google id_token exchanged, not keychained",
      "ZSFBExchangeGoogleIDToken" in account
      and 'ZSKeychainSet(@"id_token"' not in account
      and 'ZSFBKeychainSet(@"id' not in fb)
check("anonymous guest + link", "accounts:signUp" in fb
      and "FEDERATED_USER_ID_ALREADY_LINKED" in fb)
check("config keys from Info.plist, empty in build.py",
      all(k in fb for k in ("ZSFirebaseAPIKey", "ZSFirebaseProjectID",
                            "ZSFirebaseAppID"))
      and "FIREBASE_API_KEY = ''" in build
      and "FIREBASE_PROJECT_ID = ''" in build
      and "FIREBASE_APP_ID = ''" in build)
check("CFBundleVersion stays 307", "'CFBundleVersion': '307'" in build)
check("new files in clang list",
      "App/ZSFirebase.m" in build and "App/ZSAdmin.m" in build)
check("main gate above account gate",
      main.index("ZSFBHandleLaunchGates") < main.index("ZSAccountGateController"))
check("no ban UI anywhere", "ban" not in admin.lower().replace(
      "no ban", "").replace("ban/unban", "").replace("banning", ""))
check("no ban rule enforcement", "notBanned" not in rules
      and "affectedKeys().hasOnly(['banned'])" not in rules)
check("banned=false kept on profile create",
      "request.resource.data.banned == false" in rules)
check("no gradients in new UI", "CAGradient" not in fb + admin
      and "gradient" not in (fb + admin).lower())
check("fixed-color 52 tiles via ZSTheme",
      "styleIconView" in fb and "styleIconView" in admin)
check("update button only for real URL", "ZSFBValidUpdateURL" in fb)
check("admin row gated on verified admin", "ZSFBIsAdminCached" in account)
check("versioned backup + legacy kept",
      "demo-studio-backup-%@-%@.zip" in account
      and "demo-studio-backup.zip" in account)
check("docs present", (ROOT / "docs/FIREBASE.md").exists())

print()
if FAILURES:
    print(f"{len(FAILURES)} FAILURES: {FAILURES}")
    sys.exit(1)
print("ALL PASS")
