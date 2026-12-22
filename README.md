# release-tools

One release command for every Flutter app: bump `pubspec.yaml`, build the IPA and AAB, commit, tag, upload to TestFlight and Play.

## Install

```
curl -fsSL https://raw.githubusercontent.com/lumicrafte/flutter_app_release_tool/main/install.sh | bash
```

Run the same line again to update. It installs to `~/.release-tools` and links `release` into `~/.local/bin`.

## Set up once

1. **Signing (Android).** Keep a `keystore.properties` anywhere you like:
   ```
   KEY_ALIAS=...
   KEY_PATH=/absolute/path/to/upload-key.jks
   KEY_STORE_PASSWORD=...
   KEY_PASSWORD=...
   ```
   Then tell the tool where it is, once per machine (`release` also asks the first time it needs it):
   ```
   release signing /path/to/keystore.properties
   ```
   The path is remembered in `~/.config/release-tools/config`. One key serves every app, so keep a backup outside this machine.
2. **Uploads.** Fill in `~/.release-tools/fastlane/.env`: an App Store Connect API key and a Play service account JSON.

## Per app

Nothing to configure: the app name comes from `pubspec.yaml` and the Android package from `applicationId`. An optional `release.config` in the app root can override `APP_NAME`, `ANDROID_PACKAGE`, `TAG_PREFIX` or `KEYSTORE_PROPERTIES`. It holds plain `KEY=value` lines (quotes, `~` and `$HOME` are understood) and is read, never executed; the `KEYSTORE_PROPERTIES` environment variable overrides all of them.

Make the app's `android/app/build.gradle.kts` read the shared signing file:

```kotlin
val keystoreProperties = Properties()
val keystorePropertiesPath: String? = System.getenv("KEYSTORE_PROPERTIES")?.takeIf { it.isNotBlank() }
    ?: File("${System.getProperty("user.home")}/.config/release-tools/config")
        .takeIf { it.exists() }
        ?.readLines()
        ?.firstOrNull { it.startsWith("KEYSTORE_PROPERTIES=") }
        ?.substringAfter("=")
        ?.trim()
val keystorePropertiesFile = File(keystorePropertiesPath ?: "missing-keystore.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}
fun signingValue(key: String): String =
    keystoreProperties.getProperty(key)?.takeIf { it.isNotBlank() }
        ?: throw GradleException("$key is missing in $keystorePropertiesFile")

// in signingConfigs { create("release") { ... } }
keyAlias = signingValue("KEY_ALIAS")
keyPassword = signingValue("KEY_PASSWORD")
storeFile = File(signingValue("KEY_PATH"))
storePassword = signingValue("KEY_STORE_PASSWORD")
```

The first Android release of each app must be uploaded by hand in Play Console.

## Use

```
release                      # asks each question in turn
release patch --upload       # or pass everything as flags
release build --android --dry-run
```

Bump types: `patch`, `minor`, `major`, `build` (build number only), `upload` (no build: sends the artifacts already built for the current version, for example to retry a failed upload; with no `--ios`/`--android` it uploads whichever were built), and `current` (no bump: build another platform of the version in `pubspec.yaml`, for example `release current --ios` after an Android-only release; it changes and commits nothing).

The version bump is committed as `release: <app> <version>`; pass `--no-commit` to leave it uncommitted. Tagging is optional: `--tag` also tags the commit as `<app>/v<version>` (the app is the last part of the Android package, so several apps in one repo never collide). Other flags: `--ios`, `--android`, `--upload`, `--dry-run`, `--allow-dirty`.

## Flavors, entry points and compile-time values

If the app has Android `productFlavors`, extra `lib/main_*.dart` entry points, define files (`env/*.json`) or
reads `bool.fromEnvironment('KEY')` values, `release` asks about them once and offers to remember the answers
in `release.config`:

```
FLAVOR=prod
TARGET=lib/main_prod.dart
DART_DEFINE_FROM_FILE=env/prod.json
DART_DEFINES=ADS_ENABLED=true BACKGROUND_SPLIT=false
```

- `release setup` asks again. Flags override for one run: `--flavor=NAME`, `--target=FILE`,
  `--define=KEY=VALUE` (repeat), `--define-from-file=FILE`.
- The plan and `--dry-run` print the exact `flutter build` commands. Define values other than true/false and
  numbers are shown as `***`, and the contents of a define file are never printed.
- Runs without a terminal never ask. If the app has flavors and none is set, they stop with a message.
- The options are saved in `build/releases/<version>/build-options.txt`; building the other platform of the
  same version with different options prints a warning.
- `release.config` does not count as an uncommitted change. Commit it to share the setup, or leave it local.

## Native iOS apps (Xcode)

A repo with no `pubspec.yaml` and one `.xcodeproj` at the top is released as a native iOS app. Everything else
(the questions, bumps, commit and tag, upload, re-upload, undo, clean) works the same.

- **Version:** `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.pbxproj`. Every target (app,
  widgets, tests) must have the same values, and every target gets the new one, because App Store Connect
  rejects an extension whose version differs from the app. `1.0` is read as `1.0.0` and written as `1.0.1`.
- **Checks:** (`--skip-tests` skips the simulator tests but keeps the CI script) `ci_scripts/ci_post_clone.sh` runs first if it exists (with `CI_TAG` set, as for an App Store
  build), then `xcodebuild test` on an iPhone simulator with the newest iOS runtime.
- **Build:** `xcodebuild archive`, then an export for App Store Connect into `build/releases/<version>/`. The
  version in the project ships as is (`manageAppVersionAndBuildNumber` is off).
- **Signing:** automatic, signed with the App Store Connect API key from `fastlane/.env`, so Xcode needs no
  signed-in account. For automatic distribution signing, the key needs the Admin role. To use the account
  signed in to Xcode instead, put `XCODE_AUTH=account` in `release.config`.
- **Flutter iOS apps** sign the same way: with the API key set, the tool runs `flutter build xcarchive` and exports
  with `xcodebuild`, so no Xcode account is needed. Without the key it falls back to `flutter build ipa`.
- **Xcode Cloud:** if the repo has `ci_scripts/`, tagging prints a warning. A pushed tag may start an Xcode
  Cloud build that uploads the same build number.
- **`release.config` keys:** `XCODE_PROJECT` and `XCODE_SCHEME` (when the tool cannot tell), and
  `IOS_TEST_DESTINATION` (for example `platform=iOS Simulator,name=iPhone 15,OS=17.2`).

## Clean up old builds

Every release leaves its IPA and AAB in `build/releases/<version>/`, about 130 MB each. Remove the old ones:

```
release clean --dry-run      # list what would go, delete nothing
release clean                # keep the newest 3, ask before deleting the rest
release clean --keep 1 --yes # no prompt
```

The newest builds (by build number) are kept, and the version currently in `pubspec.yaml` is never removed.

## Help

`release help` (or `-h`, `--help`) lists every command, option and example, and works from any folder. The text lives in `print_help` in `release.sh`; when you add or change a flag, bump or command, update it there by hand.

## Update

```
release update      # alias: release upgrade
```

Fast-forwards the install to the latest commit and lists what changed. It works from any folder and only pulls: it does not redo the installer's other steps (the `release` link, the PATH entry, creating `fastlane/.env`). To redo those, re-run the install one-liner. It stops with a message if the install has local changes or has diverged from the remote.

## When an upload fails

A failed upload is usually a store-side problem (a declaration missing in Play Console, an agreement to accept), and the build itself is fine. So the build, the version commit and any tag are **kept**, and `release` prints how to retry:

```
release upload --android     # after fixing the problem in the store
```

Each successful upload leaves a marker in `.git/release-tools/<app id>/` (`uploaded-<version>-ios` or `-android`; the app id is the Android package or the bundle id, so two apps in one repo, say on different branches, keep their own). Markers from older versions of the tool, directly in `.git/release-tools/`, move to the first app released after updating. It lives in `.git` so `flutter clean` and `release clean` cannot erase it, and it is never committed. `release upload` skips a platform that already has a marker, so a retry never uploads twice. Sometimes fastlane reports success but the build never shows up (Apple drops a binary that fails processing). Then `release upload` asks whether to send it again, or pass `--reupload` (for example `release upload --ios --reupload`). A store that did receive the build rejects the same build number, so this cannot create a duplicate.

To take a release back instead:

```
release undo                 # remove the release commit, its tag and its build folder
```

`release undo` asks first, and refuses when the release commit is already pushed, when HEAD has moved past it, or when the tag is on the remote. It also refuses after a successful upload, because that build number is taken on the store; `--force` overrides that. It also works on a bump you left uncommitted with `--no-commit`.

`release patch --upload --rollback-on-failure` does the same undo automatically, but only when no platform was uploaded.

## Doctor

```
release doctor
```

A checklist like `flutter doctor`, working from any folder: `[✓]` is fine, `[✗]` is a problem you need to fix, `[!]` is a warning, `[–]` is an optional part you have not set up. It checks that git, flutter and fastlane are found; that the Android signing file has all four keys and a keystore that exists, and that the passwords really open it (it signs a throwaway file with the JDK's `jarsigner`, handing the passwords over through the environment, never on a command line, and reports which of the store password, key password or alias is wrong; it reads the signing file the way Gradle does, so quotes, a trailing space or a backslash in a value are flagged because Gradle keeps them literally; with several JDKs installed it passes if any accepts the passwords; skipped when no JDK or `zip` is found); and, for each store you started to fill in, that each upload setting has the right shape (key ID, issuer UUID, a `.p8` or `.json` file that exists). It warns when a secrets file is readable by other users. It never prints a value, only names and what is wrong. The installer runs it at the end, and it exits 1 when a required check fails. `release` itself runs the same password check before an Android build, so a wrong password stops it in a second instead of after the build.

## Upload progress

Neither TestFlight nor Google Play reports progress to fastlane, so while an upload runs `release` shows an estimate:

```
  Uploading Android  ▓▓▓▓▓▓▓▓░░░░░░░░░░░░ ~40%  40 of 93 MB  11.1 MB/s  0:01
```

It compares the bytes your Mac has sent on its default network interface since the upload began with the file size. Other network traffic counts too and protocol overhead makes it run slightly high, so it is an estimate and stops at 99% until fastlane reports the upload finished. If the interface cannot be read it falls back to an elapsed-time line. fastlane's own output is kept in a log that is printed, with its path, only when the upload fails. `--verbose` shows fastlane's output live instead, and a run that is not on a terminal (CI, a pipe) prints plain output. Ctrl-C stops the upload and keeps the build for `release upload`. This needs macOS (`netstat`, `route`).
