# Firebase Authentication setup for Tube Arena

Tube Arena requires a Firebase-authenticated user before the Home, Downloads, and Library routes are available. The login screen provides two methods:

- **Continue with Google** — native Google Sign-In exchanged for a Firebase credential.
- **Send login link** — Firebase passwordless email-link sign-in. This is a link, not a numeric OTP.

The app uses Firebase Authentication for the signed-in session. Watch Later, history, subscriptions, and other personalization settings remain local to the device; they are not synced to Firebase or across devices.

## 1. Firebase Android app and OAuth configuration

Use the Firebase project configured for Tube Arena.

1. Register the Android app with package name `com.tubearena.app`.
2. In Firebase Project Settings → Your apps → Android app, add the signing fingerprints for each build you intend to use:
   - The CI debug APK fingerprint for the CI/debug build.
   - The release signing certificate fingerprint for a locally or separately signed release.
   - If distributing through Google Play, also add the Play App Signing certificate fingerprints for the APK users actually receive.
3. Add both SHA-1 and SHA-256 fingerprints where available. Google Sign-In uses the Android OAuth client/signing identity; verified Android App Links for email sign-in also depend on the domain association and SHA-256.
4. In Authentication → Sign-in method, enable **Google**.
5. Download the updated `google-services.json` after the Android OAuth client and fingerprints are configured.

The JSON must contain:
- An Android OAuth client (client type 1) for `com.tubearena.app` and the relevant SHA-1.
- A Web OAuth client (client type 3). CI reads this client ID and passes it to the app as `GOOGLE_SERVER_CLIENT_ID`.

### Repository configuration file

The current repository tracks `android/app/google-services.json` so CI can validate the Firebase project, read the Web OAuth client ID, and build the debug APK. The file contains Android Firebase configuration, project identifiers, API-key metadata, and public OAuth client IDs; it is not an Admin SDK service-account key.

Do not put service-account private keys, release keystores, passwords, or user authentication tokens in the repository. Restrict the Firebase API key and review Firebase Security Rules in the Firebase/Google Cloud consoles. Do not remove the tracked JSON file unless CI is also changed to obtain a valid replacement securely.

## 2. CI debug signing

Android CI uses the GitHub Actions secret:

`DEBUG_KEYSTORE_BASE64`

It contains the Base64-encoded debug keystore that CI decodes to `~/.android/debug.keystore`. The same key must be retained across debug builds so the APK fingerprint remains stable. The workflow prints the APK SHA-1 and SHA-256 and verifies that the SHA-1 matches an Android OAuth client in `google-services.json`.

The current CI workflow uses the standard Android debug signing configuration; it does not read a separate `DEBUG_KEYSTORE_PASSWORD` secret. Do not paste the Base64 value into source files, commits, or logs, and do not regenerate it casually: changing the key changes the APK fingerprint.

There is no private keystore in the repository's `debug_keystore/` directory. That directory is not a source of a replacement key.

### Release signing is separate

The debug keystore is not a production/release signing key. Release signing is configured separately through an uncommitted `android/key.properties` file or the `TUBE_ARENA_*` environment variables documented in `android/app/build.gradle.kts`. A release build intentionally fails when release signing is not configured; CI does not silently sign a release APK with the debug key.

## 3. Enable passwordless email-link sign-in

In Firebase Console for the same project:

1. Open Authentication → Sign-in method.
2. Enable **Email/Password**.
3. Enable the **Email link (passwordless sign-in)** option under that provider.
4. In Authentication → Settings → Authorized domains, ensure the link domain used by the app is authorized.
5. Confirm the Firebase Hosting site for that domain exists and is active.

The current app's `ActionCodeSettings` uses:

`https://tube-arena-261114-106732.firebaseapp.com`

The Android manifest accepts HTTPS links for that same host at `/__/auth/links`. If the Firebase project uses a different default or custom Hosting domain, update all three places together: the URL in `GoogleAuthService`, the Android manifest intent filter, and the Firebase authorized-domain/Hosting configuration. Do not change only one of them.

Firebase's Android email-link flow uses a Hosting link domain and Android App Links. Register the correct SHA-1 and SHA-256 fingerprints in Firebase, and verify that the Hosting domain is associated with the Android app. Real email delivery and opening the received link on-device still require a device test.

The user enters an email address, receives a one-time sign-in link, and opens it on the same device where they requested it. The app stores the pending email locally until the link is completed. Duplicate delivery of the same link is handled without redeeming the one-time action code twice.

## 4. What CI verifies

The Android CI workflow checks Firebase JSON structure and package-name consistency, Dart formatting and analysis, Flutter tests, the Firebase Auth Emulator email-link flow, debug APK signing fingerprints, FlutterFire authentication calls against the Auth Emulator on an Android emulator, and installation/launch of the app on an Android emulator.

The Android authentication integration test uses a **mock Google ID token** to test the Firebase credential-exchange step. It does not open the real Google account picker or validate a real Google account on a physical phone. CI also cannot prove that an email reaches your inbox or that Firebase Console/Hosting settings are correct.

A physical-device test is still needed to confirm:
- Google account selection and real OAuth sign-in.
- Email delivery, opening the Hosting link, and returning to the authenticated app.
- Android App Links verification and session restoration on the target device.

## 5. Local development commands

Requirements are listed in the root README. From the repository root:

```bash
flutter pub get
dart format --line-length 120 --output=none --set-exit-if-changed lib test
flutter analyze --fatal-infos --fatal-warnings
flutter test
```

For a local debug build, pass the Web OAuth client ID from the type-3 entry in `android/app/google-services.json`:

```bash
flutter build apk --debug --dart-define=GOOGLE_SERVER_CLIENT_ID=<WEB_OAUTH_CLIENT_ID>
```

CI extracts this value from the JSON automatically.

## Important notes

- No YouTube Data API key is used or required by this project.
- Firebase Authentication manages the account session; no separate app database is required just to keep the user signed in.
- Watch Later, history, subscriptions, and settings are local-only and are not cloud-synced.
- A successful CI/emulator result is not proof that real Google OAuth or email delivery works on every physical device.
