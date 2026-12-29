# Firebase in Demo Studio (Build 91)

REST only — no Firebase iOS SDK, no Cloud Storage, no Blaze/billing.
Auth is Identity Toolkit REST, data is Firestore REST, large bytes stay in
the user's Drive `appDataFolder`. Security Rules live in `firestore.rules`
at the repository root and are the real authorization layer; the in-app
admin UI grants nothing by itself.

## Feature flag: empty config = Firebase off

`scripts/build.py` writes three Info.plist keys from constants at its top:

```python
FIREBASE_API_KEY = ''     # GoogleService-Info.plist API_KEY
FIREBASE_PROJECT_ID = ''  # PROJECT_ID
FIREBASE_APP_ID = ''      # GOOGLE_APP_ID
```

If any of the three is empty, Firebase is completely off: no Firebase rows
in Settings → My Account, no maintenance/announcement checks, backup and
restore keep the exact build-90 single-file Drive behaviour. Never invent
these values; copy them from the console registration below.

## Console setup (owner, one time, Spark plan)

1. Firebase console → **Create a project** → **Add Firebase to Google
   Cloud project** → select the existing `zenith-studio-519006`.
   Skip Google Analytics and AI assistance. Confirm the plan shows
   **Spark**; do not link a billing account.
2. **Add app → iOS**, bundle ID `com.demo.studio`. Download
   `GoogleService-Info.plist` and read `API_KEY`, `PROJECT_ID`,
   `GOOGLE_APP_ID`, `GCM_SENDER_ID`, `CLIENT_ID`, `REVERSED_CLIENT_ID`.
   - `GCM_SENDER_ID` (project number) should match the `763030917538`
     prefix of the existing OAuth client in `scripts/build.py`.
   - `CLIENT_ID` / `REVERSED_CLIENT_ID` must match the existing iOS OAuth
     client. If Firebase created a different iOS client, stop and
     reconcile — do not silently swap the Google sign-in client.
   - Put `API_KEY`, `PROJECT_ID`, `GOOGLE_APP_ID` into the three
     `FIREBASE_*` constants in `scripts/build.py` and rebuild.
3. **Authentication → Sign-in method**: enable **Google** and
   **Anonymous**. Do **not** upgrade to Identity Platform (it caps
   social/anonymous at 3,000 DAU on Spark), do not enable phone auth.
   The Google OAuth consent screen stays **Testing** with the owner as
   sole test user — Firebase does not change that, and this build does
   not publish to any-user. Guests (anonymous) work for everyone.
4. **Firestore Database → Create database**: Standard/Native mode.
   Location is permanent; `eur3` (Europe) is recommended for Iraq
   latency. Start in **locked mode**, then open the **Rules** tab, paste
   the repository `firestore.rules`, and publish.
5. Create the initial config document so the admin screen has something
   to edit (Firestore → Start collection → `config` → document ID `app`):
   `maintenance=false` (boolean), `minBuild=0` (number),
   `latestBuild=307` (number), `latestVersion="1.2.5"` (string),
   `updateUrl=""`, `flags={}` (map). The app also works without it
   (fail-open defaults) and the admin screen can create it on first save.
6. **Admin bootstrap**: install a build with the config filled in, sign
   in with Google once, then in **Authentication → Users** copy your
   user UID. In Firestore create collection `admins`, document ID = that
   UID, fields `email` (string) and `addedAt` (timestamp). That is the
   only admin grant path; the client can never create `admins/*` docs
   (rules deny all client writes there). Reopen Settings → My Account —
   «إدارة Demo Studio» appears.
7. Verify in Google Cloud console that these APIs are enabled (Firebase
   usually enables them): Identity Toolkit, Token Service, Cloud
   Firestore, Firebase Rules, Drive (already). Do **not** create a
   Storage bucket — Cloud Storage for Firebase requires Blaze.
8. Optional later: restrict the API key to the iOS bundle ID. The client
   already sends `X-Ios-Bundle-Identifier` on Firebase REST calls; test
   sign-in + Firestore after restricting, or calls will break.

## What the client does

- **Google sign-in**: the OAuth `id_token` is captured and exchanged
  immediately at `accounts:signInWithIdp`; it is never stored. The manual
  OAuth flow's `id_token` audience is the iOS client, while Firebase
  Google sign-in normally expects the Web client audience, so if the
  `id_token` exchange is rejected the app retries once with the Google
  `access_token` credential form. If both fail, Google/Drive sign-in
  still works and only Firebase sync stays off until a successful
  exchange (Sync Now shows a clear failure). The original iOS OAuth
  client and its redirect scheme are kept; no client is deleted. Only the
  Firebase refresh token + uid are kept in Keychain
  (`com.demo.studio.firebase`); the Firebase ID token is memory-only.
- **Migration**: a build-90 Google session refreshes its Google token on
  launch; the refreshed `id_token` is exchanged silently. If Google does
  not return one, sync stays off until the user signs in again — never a
  lockout.
- **Guest** = Firebase anonymous account. Signing in with Google while a
  guest links Google to the same uid (reports/history preserved). If that
  Google account already has a Firebase user, the app falls back to a
  plain Google session and anonymous data stays under the old uid.
- **Config/maintenance/forced update/flags**: `config/app` is public-read,
  admin-write, fetched at launch/foreground (5-minute throttle), cached,
  and **fail-open**: offline or missing config means no gate. The
  maintenance/forced-update gate sits above the account gate; a verified
  admin bypasses maintenance (sign-in button on the gate). The update
  button appears only when `updateUrl` is a real http(s) URL.
- **Announcements**: active docs, priority order, start/end filtered
  locally, shown once per device.
- **Sync**: profile + device touch once per launch; whitelisted settings
  (language, appearance, accent, build prefs — never secrets) with
  last-write-wins; project metadata (name/size/files/revision/sha256) in
  Firestore with bytes inside the Drive backup zip.
- **Versioned backups**: each backup is a new Drive file
  `demo-studio-backup-<yyyyMMdd-HHmmss>-<id>.zip` plus a
  `users/{uid}/backups/{id}` index doc; restore lists versions (the
  legacy `demo-studio-backup.zip` included); newest 5 indexed versions
  are kept. Without Firebase config/session the old single-file backup
  is used unchanged.
- **Reports**: Settings → My Account → «بلاغ مشكلة», works for Google and
  guest accounts, including during maintenance; users see their own
  reports and status.
- **Admin** (Settings → My Account → «إدارة Demo Studio», owner only):
  statistics (aggregation counts), maintenance toggle/messages,
  min/latest build, update URL/message, feature flags, announcements
  CRUD, reports triage, users list + devices. **No ban/unban in this
  build** — no UI, no rule; profiles only carry `banned=false` from
  creation for a possible future feature.
- **Delete account**: deletes all Drive backup files, own Firestore docs
  (subcollections first), own reports, the Firebase account, revokes the
  Google token, clears Keychain. An `admins/{uid}` doc cannot be deleted
  from the client (rules); remove it in the console if the owner deletes
  their own account.

## Honest limits

- **Maintenance/forced update are UI gates + Rules write-blocks.** A
  modified client can ignore the screens and keep using every on-device
  feature (building is local). Firebase does enforce: no user-data
  writes during maintenance (admins exempt, reports allowed), non-admins
  cannot touch config/announcements/other users' data, nobody can
  self-grant admin. A client-claimed build number in rules would be
  spoofable, so `minBuild` is not presented as protection.
- **App Check is not enforced.** App Attest/DeviceCheck validation is
  bound to the registered Apple Team ID + bundle ID + entitlement;
  sideloaded installs are re-signed with other teams, so legitimate
  installs would fail attestation and be locked out.
- **No Cloud Storage**: it requires the Blaze plan. All bytes are in
  Drive `appDataFolder`, which counts against the user's Drive quota.
- The API key in the app is an identifier, not a secret; protection is
  Rules + Auth (+ optional key restriction, step 8).
- Anonymous guests can be mass-created (Auth limits account creation to
  100/hour/IP); report fields are size-validated but not rate-limited
  without a backend.
- Spark quotas are hard stops (Firestore 1 GiB, 50K reads/day, 20K
  writes/day). This design is metadata-only with launch-only touches;
  if quota exhausts, sync pauses until reset and local work is unaffected.
- Drive backup upload still loads the whole zip in memory (multipart);
  resumable upload for very large project sets is a follow-up.

## Device verification order (after console config)

Google sign-in → Firebase exchange succeeds → `users/{uid}` profile
created → config fetch → admin row appears after bootstrap → maintenance
toggle from the admin screen → report round-trip → versioned backup +
restore list → guest anonymous → guest→Google link → settings sync.
Each step needs its own on-device verdict; nothing above is proven until
then.
