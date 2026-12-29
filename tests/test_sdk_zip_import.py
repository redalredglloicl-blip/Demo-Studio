#!/usr/bin/env python3
"""Local logic tests for Demo Studio build 91 SDK ZIP import.

Mirrors the rules implemented in App/ZSSwiftSDK.m (locate root, manifest,
exact file set, size+SHA-256 vs pinned index, caps) and the extraction
rules relied on from App/ArchiveImport.m (traversal/symlink/duplicate
rejection, __MACOSX drop, streaming caps). Uses a tiny fake SDK + index;
no real Apple SDK content. Caps are scaled down proportionally.
"""
import hashlib, io, json, os, sys, zipfile

INDEX_SHA = "11e16481cca783c8f4aee114dc3d6cd9714cc0bf6f3b5f6f0b356e5a868ce8d3"
VERSION = "27.3"
FILES = {
    "SDKSettings.json": b'{"Version":"27.3"}',
    "SDKSettings.plist": b"<plist/>",
    "System/Library/Frameworks/Foundation.framework/Foundation.tbd": b"--- !tapi-tbd\n" * 50,
    "System/Library/Frameworks/UIKit.framework/Headers/UIKit.h": b"@interface UIView\n@end\n",
    "usr/include/stdio.h": b"int printf(const char*, ...);\n",
    "usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface": b"// swift-interface\n" * 20,
}
DIRS = ["System", "System/Library", "usr", "usr/include", "usr/empty-dir"]
INDEX = {"sdkVersion": VERSION, "entries":
         [{"kind": "dir", "path": d} for d in DIRS] +
         [{"kind": "file", "path": p, "size": len(b),
           "sha256": hashlib.sha256(b).hexdigest()} for p, b in FILES.items()]}
MANIFEST = {"sdkName": "iphoneos", "sdkVersion": VERSION,
            "indexSHA256": INDEX_SHA, "files": len(FILES)}
# Scaled caps (real: zip 384MB, expanded 320MB, file 64MB, entries 20000)
CAP_EXPANDED, CAP_FILE, CAP_ENTRIES = 200_000, 100_000, 200

def clean_relative(name):
    if not name or any(ord(c) < 32 for c in name):
        return None
    name = name.replace("\\", "/")
    if name.startswith("/") or ":" in name:
        return None
    parts = []
    for part in name.split("/"):
        if part == "..":
            return None
        if part and part != ".":
            parts.append(part)
    return "/".join(parts)

def extract(zf):
    """ArchiveImport semantics -> dict path->bytes, or raise ValueError."""
    out, seen, total, count = {}, set(), 0, 0
    for info in zf.infolist():
        count += 1
        if count > CAP_ENTRIES:
            raise ValueError("limit entries")
        rel = clean_relative(info.filename)
        if rel is None:
            raise ValueError(f"traversal {info.filename}")
        if any(p == "__MACOSX" or p == ".DS_Store" or p.startswith("._")
               for p in rel.split("/")):
            continue
        mode = (info.external_attr >> 16) & 0o170000
        if mode == 0o120000:
            raise ValueError(f"symlink {rel}")
        if info.is_dir() or not rel:
            continue
        key = rel.lower()
        if key in seen:
            raise ValueError(f"duplicate {rel}")
        seen.add(key)
        if info.file_size > CAP_FILE or total + info.file_size > CAP_EXPANDED:
            raise ValueError("limit size")
        data = zf.read(info.filename)
        total += len(data)
        if len(data) > CAP_FILE or total > CAP_EXPANDED:
            raise ValueError("limit size")
        out[rel] = data
    return out

def is_root(tree, prefix):
    def has(p): return (prefix + p) in tree
    if has(".zs-sdk-manifest.json"):
        return True
    return has("SDKSettings.json") and any(k.startswith(prefix + "System/") for k in tree) \
        and any(k.startswith(prefix + "usr/") for k in tree)

def locate(tree):
    named = f"iphoneos-{VERSION}/"
    if is_root(tree, named):
        return named
    if is_root(tree, ""):
        return ""
    tops = {k.split("/")[0] for k in tree if "/" in k}
    if len(tops) != 1:
        return None
    wrapper = tops.pop() + "/"
    if is_root(tree, wrapper + named):
        return wrapper + named
    if is_root(tree, wrapper):
        return wrapper
    return None

def verify(tree, prefix):
    expected = {e["path"]: e for e in INDEX["entries"] if e["kind"] == "file"}
    mp = prefix + ".zs-sdk-manifest.json"
    if mp in tree:
        m = json.loads(tree[mp])
        if m.get("indexSHA256") != INDEX_SHA or m.get("sdkVersion") != VERSION \
           or m.get("sdkName", "iphoneos") != "iphoneos" \
           or m.get("files", len(expected)) != len(expected):
            return "manifest mismatch"
    found = {k[len(prefix):] for k in tree if k.startswith(prefix)}
    extra = found - set(expected) - {".zs-sdk-manifest.json", ".zs-journal.json"}
    if extra:
        return f"extra {sorted(extra)[0]}"
    missing = set(expected) - found
    if missing:
        return f"missing {sorted(missing)[0]}"
    for path, e in expected.items():
        data = tree[prefix + path]
        if len(data) != e["size"] or hashlib.sha256(data).hexdigest() != e["sha256"]:
            return f"hash {path}"
    return None

def make_zip(entries):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in entries:
            if isinstance(data, tuple) and data[0] == "symlink":
                info = zipfile.ZipInfo(name)
                info.external_attr = 0o120777 << 16
                z.writestr(info, data[1])
            else:
                z.writestr(name, data)
    buf.seek(0)
    return zipfile.ZipFile(buf)

def sdk_entries(prefix="", manifest=MANIFEST, files=None):
    entries = [(prefix + p, b) for p, b in (files or FILES).items()]
    if manifest is not None:
        entries.append((prefix + ".zs-sdk-manifest.json", json.dumps(manifest)))
    return entries

def run(entries):
    tree = extract(make_zip(entries))
    root = locate(tree)
    if root is None:
        return "no root"
    return verify(tree, root) or "OK"

CASES = []
def case(name, entries, expect):
    CASES.append((name, entries, expect))

case("direct root", sdk_entries(), "OK")
case("iphoneos-27.3 folder", sdk_entries("iphoneos-27.3/"), "OK")
case("one wrapper", sdk_entries("MyExport/"), "OK")
case("wrapper + iphoneos-27.3", sdk_entries("DemoSwiftSDK/iphoneos-27.3/"), "OK")
case("__MACOSX + DS_Store ignored",
     sdk_entries("iphoneos-27.3/") + [("__MACOSX/iphoneos-27.3/._SDKSettings.json", b"x"),
                                       ("iphoneos-27.3/.DS_Store", b"x")], "OK")
case("no manifest, hashes prove it", sdk_entries("iphoneos-27.3/", manifest=None), "OK")
case("journal allowed", sdk_entries("iphoneos-27.3/") +
     [("iphoneos-27.3/.zs-journal.json", b"{}")], "OK")
case("traversal ../", sdk_entries() + [("../evil.txt", b"x")], "traversal")
case("traversal inside", sdk_entries("iphoneos-27.3/") +
     [("iphoneos-27.3/usr/../../evil", b"x")], "traversal")
case("absolute path", sdk_entries() + [("/etc/passwd", b"x")], "traversal")
case("symlink entry", sdk_entries() + [("usr/lib/libSystem.tbd", ("symlink", "/etc/passwd"))],
     "symlink")
case("extra file", sdk_entries("iphoneos-27.3/") +
     [("iphoneos-27.3/usr/include/evil.h", b"x")], "extra")
case("missing file", sdk_entries("iphoneos-27.3/", files={
     k: v for k, v in FILES.items() if "stdio" not in k}), "missing")
case("corrupted file", sdk_entries("iphoneos-27.3/", files={
     **FILES, "usr/include/stdio.h": b"tampered!\n" + b" " * 17}), "hash")
case("bad manifest indexSHA", sdk_entries("iphoneos-27.3/", manifest={
     **MANIFEST, "indexSHA256": "0" * 64}), "manifest")
case("bad manifest version", sdk_entries("iphoneos-27.3/", manifest={
     **MANIFEST, "sdkVersion": "26.0"}), "manifest")
case("zip bomb over expanded cap", sdk_entries() +
     [("bomb.bin", b"\0" * (CAP_EXPANDED + 1))], "limit")
case("duplicate case-insensitive", sdk_entries() +
     [("sdksettings.json", b"x")], "duplicate")
case("not an SDK", [("readme.txt", b"hi")], "no root")
case("two wrappers ambiguous", sdk_entries("A/") + sdk_entries("B/"), "no root")

def main():
    failed = 0
    for name, entries, expect in CASES:
        try:
            got = run(entries)
        except ValueError as e:
            got = str(e)
        ok = got.startswith(expect)
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {got} (expect {expect})")
        failed += 0 if ok else 1
    # Real pinned index fits the real caps with headroom.
    idx_path = os.path.join(os.path.dirname(__file__), "..",
                            "Resources/SwiftSDK/iphoneos-27.3.json")
    idx = json.load(open(idx_path))
    files = [e for e in idx["entries"] if e["kind"] == "file"]
    total = sum(e["size"] for e in files)
    checks = [
        ("index sdkVersion", idx["sdkVersion"] == VERSION),
        ("entries under cap", len(idx["entries"]) < 20000),
        ("expanded under cap", total < 320 << 20),
        ("max file under cap", max(e["size"] for e in files) < 64 << 20),
        ("every file has sha256", all(e.get("sha256") for e in files)),
        ("no symlink entries", all(e["kind"] in ("file", "dir") for e in idx["entries"])),
    ]
    for name, ok in checks:
        print(f"{'PASS' if ok else 'FAIL'}  real index: {name}")
        failed += 0 if ok else 1
    print(f"\n{len(CASES) + len(checks) - failed}/{len(CASES) + len(checks)} passed")
    return 1 if failed else 0

if __name__ == "__main__":
    sys.exit(main())
