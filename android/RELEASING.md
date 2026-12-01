# Releasing the Android app (mandatory updates)

The Android app opens straight away and never checks for updates at start-up.
It checks GitHub **in the background at most once every 24 hours** (the time of
the last successful check is stored on the phone). A check that fails because the
phone is offline is retried when the network comes back. When a newer version is
published, the phone downloads the APK in the background, and once the download
is verified the whole app is blocked behind an **Update Required** screen with a
single **Install update** button until it is installed. There is no "Later".
If the background download keeps failing, the same screen appears with the reason
and an **Update Now** button.

Employees can also check at once from **Profile → App updates → Check for updates**
(it ignores the 24-hour rule and shares the same check and download).

Because checks are daily, a new release reaches a phone within about 24 hours of
publishing (sooner if that phone has not checked yet that day).

Every published version is mandatory. Publish only builds you have tested.

## How it works

| Piece | What it does |
|---|---|
| `mobileUpdates.js` | Android only (does nothing in the browser or the Windows app). Checks the manifest in the background once every 24 hours, downloads a newer APK in the background, then shows the mandatory Install screen. |
| `AppUpdaterPlugin.java` | Reads the installed version from Android, downloads the APK into the app's private cache (resumes after interruptions), checks the SHA-256, package name, versionCode and **signing certificate**, then opens Android's installer. |
| GitHub release `android-v<version>` | Holds `Practice-Manager-<version>.apk`. Pre-release, so the Windows app never sees it. |
| GitHub release `android-latest` | Holds `android-update.json`. **This file decides what every phone must install.** Never delete this release. |

`android-update.json`:

```json
{
  "versionCode": 3,
  "versionName": "1.0.2",
  "apkUrl": "https://github.com/soudagarzaheera/Task-manager/releases/download/android-v1.0.2/Practice-Manager-1.0.2.apk",
  "sha256": "<64 hex characters>",
  "size": 5528477,
  "releaseNotes": "What changed, shown to employees",
  "publishedAt": "2026-12-01T10:00:00.000Z"
}
```

Do not edit it by hand. `scripts/publish-android.mjs` writes it.

## Signing key (critical)

- Every update **must** be signed with the existing Practice Manager keystore
  (certificate `CN=Fynalliance Advisors`, SHA-256
  `3854c3cd7792bcd5a16a78139ec67246207bfdaa9506f82d92f12657a9ff78fd`).
  Android refuses to install an update signed with any other key, and the app
  and the publish script both refuse it first.
- If the keystore is lost, existing phones can never be updated again: every
  employee would have to uninstall and reinstall (losing local app data).
  **Back it up** (keystore file + passwords) somewhere safe outside this repo.
- Never commit it. `android/.gitignore` now ignores `*.jks`, `*.keystore` and
  `keystore.properties`.
- Do not change the package name `com.fynalliance.practicemanager`.

## Publishing a new version

One-time setup on the publishing computer:

- Android Studio (already used to build the APK).
- GitHub CLI: install from https://cli.github.com, then run `gh auth login`
  with an account that can create releases on `soudagarzaheera/Task-manager`.

For each release:

1. **Raise the version** in `android/app/build.gradle`:
   ```gradle
   versionCode 3          // +1 every release (the updater compares this)
   versionName "1.0.2"    // shown to employees
   ```
2. **Build the web app and copy it into Android:**
   ```
   npm run build
   npx cap sync android
   ```
3. **Build the signed APK** in Android Studio: *Build → Generate Signed App
   Bundle / APK → APK*, choose the existing keystore, build variant
   **release**. The APK appears at `android/app/release/app-release.apk`,
   next to `output-metadata.json`.
4. **Test it** on a phone (install over the current version).
5. **Check it** without publishing:
   ```
   node scripts/publish-android.mjs --apk android/app/release/app-release.apk --notes release-notes.txt --dry-run
   ```
   This confirms the package name, release build, production signing
   certificate and a versionCode higher than the one published.
6. **Publish:**
   ```
   node scripts/publish-android.mjs --apk android/app/release/app-release.apk --notes release-notes.txt
   ```
   `--notes` takes a text file or a short quoted text. The script creates the
   `android-vX.Y.Z` pre-release with the APK, checks the upload, and only then
   replaces `android-update.json`. From that moment every phone with a lower
   versionCode must update.

### Taking a bad release back

Phones that already installed it cannot be downgraded (Android does not allow
it). Fix the problem, raise `versionCode` again, and publish the fix. That
becomes mandatory for everyone, including those on the bad version.

## The first updater release (one manual install)

Phones running the current APK (versionCode 1, "1.0") don't have the updater
yet, so they can't update themselves. For the first release only:

1. Build version `1.0.1` (versionCode 2, already set in `build.gradle`),
   signed with the existing keystore, and publish it with the script.
2. Share the APK with employees (download link from the `android-v1.0.1`
   release) and have them install it **over** the existing app. Do not uninstall
   first, or their app data is lost. Android shows "Update this app?" because
   the package and signing key are the same.
3. From then on, every later release reaches them automatically.

## Permissions

- `REQUEST_INSTALL_PACKAGES` (added to `AndroidManifest.xml`): lets the app open
  Android's installer. The first time, Android asks the employee to allow
  "Install unknown apps" for Practice Manager; the update screen takes them
  straight to that setting and continues by itself when they come back.
- No storage permission is needed: the APK is downloaded to the app's private
  cache and deleted after the update is installed.

## Testing a release

On a phone with the previous version installed:

1. Publish the new version. Open the app: **Update Required** shows the
   installed and latest versions and the release notes, with only **Update Now**.
2. Tap Update Now. The progress bar and percentage advance.
3. If asked, allow "Install unknown apps", then press Back. Installation
   continues automatically.
4. Tap **Cancel** on Android's install screen. The app stays blocked, and the
   button becomes **Install update** (no new download).
5. Close and reopen the app. It is still blocked.
6. Install for real, then tap **Open**. The app opens normally and you are still
   signed in.
7. Turn on airplane mode, then reopen the app. It opens normally (the check
   could not be done). Turn airplane mode off and the check runs again by
   itself: if a newer version is published, the app is blocked at once.
