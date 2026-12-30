# Cross-platform builds and releases

Use the **flint-app-all-platforms** GitHub Actions workflow for regular testing.
It runs on pushes to `main` and `nova/**`, pull requests to `main`, and manual
dispatch. Download each platform's artifact from the workflow run.

- Android APK and AAB are **debug-signed test builds only**; they are not suitable
  for store uploads or updating a release-signed installation.
- iOS IPA is unsigned and must be re-signed before installation.
- macOS app is not notarized. Windows is an executable bundle.
- Linux includes the Vulkan backend and uses a portable Haswell+ (AVX2/FMA/F16C)
  CPU baseline, rather than baking in the hosted runner's CPU. Local Linux
  builds still optimize for the current machine by default.

The build uses the repository's pinned native sources. Stable Diffusion's
native Git submodule is required on Android and iOS, not for the desktop jobs.
The workflow also runs Flutter analysis and unit tests independently of the
five platform builds, and fails if an expected artifact is missing.

## Publishing a version

The **Build and publish release** workflow publishes version tags using
`v` + valid [SemVer](https://semver.org/) (for example `v1.0.19` or
`v1.0.19-beta.1`). A tag push triggers it, or it can be dispatched manually
with an *existing tag* as the input. All platforms are built from the same
resolved commit; the tag is checked again before publication.

### Stable release (for example `v1.0.19`)

Before creating a stable release, configure these repository GitHub Actions secrets
in **Settings → Secrets and variables → Actions**:

| Secret | Value |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded contents of your existing release keystore |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Existing signing key alias |
| `ANDROID_KEY_PASSWORD` | Existing signing key password |

Use the same signing key as existing release installations; never commit the
key or passwords. Keep a safe backup of that key. The release workflow fails
with an actionable message if any signing secret is missing, rather than
publishing an APK using a temporary debug key. Android packages are checked
for signatures before upload, and a debug certificate is rejected in stable
mode. Stable Android assets retain their names `app-release.apk` and
`app-release.aab`. For local builds, continue to use
`android/key.properties` as described in the README.

### Test prerelease (for example `v1.0.19-beta.1`)

Only a valid SemVer prerelease identifier (the hyphen-delimited part) enables
the explicit debug signing path. Build metadata alone, e.g. `v1.0.19+build.1`,
is still a stable tag and requires the persistent signing key. Invalid tags
fail before checkout.

The prerelease builds a **debug APK** and a release-variant AAB signed with
the temporary Android debug key. The Android assets are named
`app-debug-signed-test.apk` and `app-debug-signed-test.aab`; no production
signing secrets are read for them. The workflow verifies both debug signatures
and publishes with GitHub's prerelease flag and a test-only warning. The
prerelease does not replace the latest stable release.

**Install only on an isolated test device or test profile.** A debug-signed
package cannot upgrade any installed package signed with a different key,
including a previous beta signed on another runner. Back up your chats/models
before intentionally uninstalling an existing installation; a fresh installation
does not preserve its app-private data. Do not upload debug packages to Play.

A successful stable release or test prerelease requires Android APK/AAB, iOS IPA, Linux tarball/AppImage,
Windows ZIP and macOS ZIP. The release job verifies all expected files before
publishing. It does not publish to any app store and does not sign iOS or
notarize macOS. Run the normal CI workflow first if you only need test builds.

## Store packages

Store packages are opt-in. Normal builds, including the APK and AAB made by
`release.yml`, keep in-app updates, Shizuku and all-files access.

```bash
flutter build appbundle --release --dart-define=PRIVATELM_STORE=true
python3 tool/check_store.py --android --production
```

`PRIVATELM_STORE=true` uses `android/app/src/play/AndroidManifest.xml`, which
removes the install, broad storage, boot, battery exemption and Shizuku
entries. The check reads the last merged release manifest, checks 16 KiB
library alignment and, with `--production`, rejects the debug certificate.

Builds use Android SDK 37.0. Still open before a store submission: iOS
unrestricted HTTP is rejected by `--production` if enabled, and there is no
published privacy policy or report form. Nothing here uploads to a store.

Set repository variables or local environment variables `PRIVACY_URL` and
`REPORT_URL` to public HTTPS pages. The first is a published privacy policy.
The second must be a working private form for the developer to receive and
review reports. Keep form navigation on the same origin. The app opens it
without adding message text, identifiers or attachments. If either URL is
missing, its entry is hidden. Test builds may omit these values.

Run the following in a clean release checkout with the upload key configured.
Use the same environment for the checks and the builds.

```bash
set -e
python3 tool/check_store.py --production
flutter test
flutter build appbundle --release --dart-define=PRIVATELM_STORE=true \
  --dart-define="PRIVACY_URL=$PRIVACY_URL" --dart-define="REPORT_URL=$REPORT_URL"
python3 tool/check_store.py --android --production
```

The check reads the merged Android release manifest, checks ELF segment
alignment and rejects the Android debug certificate in production mode.
Verify the upload certificate fingerprint in Play Console. Check the actual
per-device download size, foreground service declarations (dataSync and
specialUse), Data safety answers, ratings, model licenses and AI content
safeguards. Confirm report delivery with a synthetic report before submission.

On macOS, build the native iOS dependencies as in the release workflow.
Run `xcrun swift tool/prepare_ios_icons.swift` in the disposable build checkout
to package the app icons on white. Use a provisioned Runner target and the
correct Apple team. Inspect the combined privacy report including SDKs.

```bash
flutter build ipa --release \
  --dart-define="PRIVACY_URL=$PRIVACY_URL" --dart-define="REPORT_URL=$REPORT_URL"
```

Validate the signed archive in Xcode. Review App Privacy, encryption export
questions and review instructions. The unsigned IPA from GitHub is a test
artifact. Verify a fresh install and an upgrade on real devices, including
offline startup, model download and cancellation, local chat, cloud consent
and revocation, declined permissions, iPad sharing, and LAN sharing on/off.
Check custom HTTP servers against iOS transport restrictions. Verify that
the optional integrations, generated code and agent capabilities match the
submitted app description and store policies.

### Direct Android OTA updates

For a stable release, set the app version (for example `1.0.20+20`) before
tagging `v1.0.20`. Increment both the visible version and the Android build
number. The release workflow checks that the tag matches the visible version
and passes the publishing repository as `PRIVATELM_UPDATE_REPO` to the direct APK.
Keep the application ID and signing key consistent across upgrades.

The direct APK checks the latest stable GitHub release. Keep the universal
`app-release.apk` asset available with its GitHub SHA-256 digest and byte size.
A missing or invalid digest must prevent installation. Android prompts the
user to approve installation and enforces signing continuity. Store builds
use their store update channel. For release acceptance, upgrade a device
from the previous signed APK, check retained settings and verify the prompt
does not recur after restarting the new version.
