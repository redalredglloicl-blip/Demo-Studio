#import <UIKit/UIKit.h>

// Demo Studio Build 91 — Firebase via REST only (no Firebase SDK).
//
// Configuration comes from Info.plist keys written by scripts/build.py:
//   ZSFirebaseAPIKey, ZSFirebaseProjectID, ZSFirebaseAppID
// If any of them is empty/missing Firebase is OFF: every entry point below
// becomes a no-op, Firebase rows stay hidden, and the app behaves exactly
// as build 90. No config value is invented in code. See docs/FIREBASE.md.
//
// Auth: Identity Toolkit REST. The Google id_token is exchanged immediately
// and never stored; only the Firebase refresh token + uid live in Keychain
// (service com.demo.studio.firebase). The Firebase ID token is memory-only.
// Data: Firestore REST; Security Rules (firestore.rules) authorize.
// Large bytes stay in Drive appDataFolder (no Cloud Storage / Blaze).

NS_ASSUME_NONNULL_BEGIN

typedef void (^ZSFBCompletion)(BOOL ok, NSString *_Nullable message);
typedef void (^ZSFBDataCompletion)(id _Nullable result, NSString *_Nullable message);

// ---- configuration / state ----
BOOL ZSFBEnabled(void);                 // all three Info.plist keys non-empty
BOOL ZSFBHasSession(void);              // stored Firebase refresh token + uid
NSString *_Nullable ZSFBUserID(void);
NSString *_Nullable ZSFBProvider(void); // @"google" / @"anonymous" / nil
BOOL ZSFBIsAdminCached(void);           // last verified admins/{uid} / claim
NSInteger ZSFBCurrentBuild(void);       // CFBundleVersion as integer
NSString *ZSFBCurrentVersion(void);     // CFBundleShortVersionString
NSString *ZSFBLocalized(NSString *arabic, NSString *english);

// ---- remote config / gates (fail-open) ----
typedef NS_ENUM(NSInteger, ZSFBGateDecision) {
    ZSFBGateDecisionNone = 0,        // proceed (maybe update notice)
    ZSFBGateDecisionMaintenance = 1, // full-screen maintenance (admin bypass)
    ZSFBGateDecisionForcedUpdate = 2 // full-screen forced update
};
// Pure decision, unit-tested: maintenance and forced update block normal
// users only; a verified admin/management account is exempt from both.
// Forced update (build 100) is config minBuild above the running build,
// flags.forcedUpdateMinVersion above the running version, or an explicit
// flags.forcedUpdateEnabled=YES with no minimum (disable this version);
// flags.forcedUpdateEnabled=NO is an explicit clear and wins over a stale
// minimum. The version-aware form is what the gates use; the build-only
// form is kept for compatibility.
ZSFBGateDecision ZSFBDecisionForConfig(NSDictionary *_Nullable config,
                                       NSInteger currentBuild, BOOL isAdmin);
ZSFBGateDecision ZSFBDecisionForConfigVersion(NSDictionary *_Nullable config,
                                              NSInteger currentBuild,
                                              NSString *_Nullable currentVersion,
                                              BOOL isAdmin);
BOOL ZSFBVersionIsBelow(NSString *_Nullable version,
                        NSString *_Nullable minimumVersion);
NSDictionary *ZSFBConfig(void);          // cached config or fail-open defaults
BOOL ZSFBFlagBool(NSString *key, BOOL fallback);
NSString *_Nullable ZSFBFlagString(NSString *key);
// Developer Telegram username shown in Settings and on the forced-update
// screen: flags.developerUsername, then the on-device cache, then
// @nopiae. Always returned with a leading @.
NSString *ZSFBDeveloperUsername(void);
// Record a config the admin just saved (or a fresh fetch): updates the
// config cache, the developer-username cache, and the explicit
// forced-update cache, so every screen agrees immediately.
void ZSFBNoteConfigSaved(NSDictionary *config);
// Fetch config (throttled), present maintenance above `presenter` when
// required, otherwise run `proceed` (account gate etc.). Forced update
// is deliberately NOT presented here before login: it activates only
// after login + account verification (below), for normal users only.
// When Firebase is off this calls proceed immediately (build-90 behaviour).
void ZSFBHandleLaunchGates(UIViewController *presenter, void (^proceed)(void));
// After login (Google or guest): bootstrap Firebase, verify the account
// (admin check), force-fetch config, then present the forced-update /
// maintenance gate for a normal user or run `proceed`. Offline, the
// cached session/admin verdict and the cached forced state decide, so
// turning Wi-Fi off and reopening cannot bypass a known forced update.
void ZSFBCheckGatesAfterAccountVerification(UIViewController *presenter,
                                            void (^_Nullable proceed)(void));
// Foreground refresh: re-check config and gates over the topmost screen.
// Forced update is only (re)presented when an account/guest session is
// present; before login the account gate comes first.
void ZSFBRefreshGates(UIViewController *root);
// Announcement banner + dismissible update notice, after gates pass.
void ZSFBPresentAnnouncementsAndUpdateNotice(UIViewController *presenter);

// ---- auth ----
// Exchange a fresh Google id_token (never stored). If an anonymous Firebase
// session exists it is linked to the same uid; if that Google account is
// already linked elsewhere, falls back to a plain Google Firebase session.
void ZSFBExchangeGoogleIDToken(NSString *idToken, NSString *_Nullable email,
                               ZSFBCompletion _Nullable done);
// Preferred: id_token first, Google access_token fallback (manual OAuth
// id_token audience is the iOS client, not Firebase's Web client).
void ZSFBExchangeGoogleCredential(NSString *_Nullable idToken,
                                  NSString *_Nullable accessToken,
                                  NSString *_Nullable email,
                                  ZSFBCompletion _Nullable done);
// Guest: create (or reuse) an anonymous Firebase account.
void ZSFBEnsureAnonymous(ZSFBCompletion _Nullable done);
// Refresh the Firebase ID token from the stored refresh token.
void ZSFBRefreshSession(ZSFBCompletion _Nullable done);
// After any successful auth: profile + device touch (once per launch),
// settings pull/push, admin verification.
void ZSFBOnAuthenticated(NSString *_Nullable email, NSString *_Nullable displayName);
void ZSFBVerifyAdmin(void (^_Nullable done)(BOOL isAdmin));
void ZSFBClearSession(void); // sign-out: drop Firebase Keychain items
// Delete own Firestore data + Firebase account (Drive files are removed by
// ZSAccount, which owns the Google token). Completion always runs.
void ZSFBDeleteAccountData(ZSFBCompletion _Nullable done);

// ---- sync ----
void ZSFBSyncSettings(ZSFBCompletion _Nullable done);
void ZSFBSyncProjectMetadata(NSArray<NSDictionary *> *projects,
                             ZSFBCompletion _Nullable done);
// Versioned-backup index (bytes live in Drive; see ZSAccount).
void ZSFBRecordBackup(NSDictionary *backup, ZSFBCompletion _Nullable done);
void ZSFBListBackups(ZSFBDataCompletion done); // NSArray<NSDictionary *>
void ZSFBDeleteBackupRecord(NSString *backupID, ZSFBCompletion _Nullable done);
NSString *ZSFBSyncStatusSubtitle(void);

// ---- reports UI (الإعدادات → حسابي → بلاغ مشكلة) ----
UIViewController *ZSFBReportController(void);
UIViewController *ZSFBMyReportsController(void);

// ---- Firestore REST primitives (also used by ZSAdmin) ----
// Paths are relative document paths, e.g. @"config/app", @"users/<uid>".
// `fields` are plain Foundation values; encoding is handled here.
// serverTimeFields are set via commit REQUEST_TIME transforms and must not
// also appear in `fields`. exists: @YES create-only, @NO update-only,
// nil upsert.
void ZSFBGetDocument(NSString *path, BOOL authenticated,
                     void (^done)(NSDictionary *_Nullable fields,
                                  BOOL exists, NSString *_Nullable message));
void ZSFBWriteDocument(NSString *path, NSDictionary *fields,
                       NSArray<NSString *> *_Nullable serverTimeFields,
                       NSNumber *_Nullable mustExist, ZSFBCompletion _Nullable done);
void ZSFBDeleteDocument(NSString *path, ZSFBCompletion _Nullable done);
// Query one collection. `whereField`/`whereOp`/`whereValue` optional
// (op: EQUAL, GREATER_THAN_OR_EQUAL, ...). Returns array of dictionaries
// with @"_id" plus decoded fields.
void ZSFBQueryCollection(NSString *collection,
                         NSString *_Nullable whereField,
                         NSString *_Nullable whereOp, id _Nullable whereValue,
                         NSString *_Nullable orderByField, BOOL descending,
                         NSInteger limit, ZSFBDataCompletion done);
// List a subcollection by full path, e.g. @"users/<uid>/devices".
// Rows carry @"_id" and @"_path" plus decoded fields.
void ZSFBListDocuments(NSString *collectionPath, ZSFBDataCompletion done);
void ZSFBCountCollection(NSString *collection,
                         NSString *_Nullable whereField,
                         NSString *_Nullable whereOp, id _Nullable whereValue,
                         void (^done)(NSInteger count, NSString *_Nullable message));
// Valid Firebase ID token (refreshing once if needed) for admin calls.
void ZSFBWithIDToken(void (^done)(NSString *_Nullable idToken));

// ---- pure helpers (unit-tested) ----
NSDictionary *ZSFBEncodeValue(id value);
id ZSFBDecodeValue(NSDictionary *value);
NSDictionary *ZSFBEncodeFields(NSDictionary *fields);
NSDictionary *ZSFBDecodeFields(NSDictionary *fields);
NSDictionary *_Nullable ZSFBDecodeJWTPayload(NSString *jwt);

NS_ASSUME_NONNULL_END
