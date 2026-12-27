# Google account setup (one time, free)

Sign-in + Drive backup code is in `App/ZSAccount.m`, but Google requires
an OAuth client owned by the developer account. Until configured, the
account screen explains this instead of faking sign-in.

1. Google Cloud Console: create/select a project (free).
2. Enable **Google Drive API**.
3. OAuth consent screen: External, add scope `drive.appdata`.
4. Credentials -> Create OAuth client ID -> **iOS**, bundle ID
   `com.zenith.studio`.
5. Put the Client ID in `scripts/build.py` key `ZSGoogleOAuthClientID`
   and add its reversed form (`com.googleusercontent.apps.<prefix>`)
   to `CFBundleURLSchemes` next to `zenithstudio`.
6. Rebuild. Sign-in persists in Keychain; backup/restore uses Drive
   `appDataFolder` file `zenith-studio-backup.zip` (projects only).
