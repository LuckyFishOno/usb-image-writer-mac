# Sparkle updates

Version 1.1.1 uses build 3. Version 1.1.0 (build 2) introduced Sparkle 2.10.1. The app menu includes **Check for
Updates…** and **Automatically Check for Updates** (also translated to Traditional
Chinese). Checks are enabled by default, run on Sparkle's daily schedule, and can
be disabled in the menu. Downloading and installing always require user action.
Image preparation, USB writing and verification block new checks and defer an
already requested update restart until the operation finishes. CLI commands and
`--preview` never start the updater.

## Update source and trust

- Feed: `https://raw.githubusercontent.com/LuckyFishOno/usb-image-writer-mac/main/appcast.xml`
- Release v1.1 uses the filename USB-Image-Writer-for-Mac-1.1.0.dmg.
  Its embedded app version remains 1.1 (build 2); only the download name was normalized.
- Version 1.1.1 (build 3) downloads its signed ZIP from GitHub Releases.
  The DMG is available for manual installation.
- The app reads the stable feed URL above, configured by `SUFeedURL`.
  An `appcast.xml` Release asset is an optional snapshot for inspection and
  archiving. Uploading it does not replace the live feed on `main`.
  Keep the existing URL for installed clients.
- Both feed and archive must carry valid Ed25519 signatures. Archives are verified
  before extraction. The public key is in `resources/sparkle-public-key.txt` and is
  embedded as `SUPublicEDKey`.
- The private key is in the maintainer's login Keychain under Sparkle's **Private
  key for signing Sparkle updates**, account
  `io.github.luckyfishono.usb-image-writer-mac`. It is never included in the source
  tree, app, archive or feed. Allow Sparkle's `generate_appcast`
  access when macOS requests it.
- Publish each signed archive before publishing its feed entry. Version 1.0 has
  no updater, so its users must manually install version 1.1 once.

Sparkle archive signing is separate from Apple Developer ID signing/notarization;
this app still uses ad-hoc code signing by default.

## Build and package

`bash build.sh` downloads the pinned Sparkle archive on its first run and checks
SHA-256 before extraction. Following builds reuse the verified archive in
`build/downloads/`. It compiles both architectures, embeds the framework with its
symlinks, signs nested helpers inside-out, and verifies the final app signature.

`bash package.sh` builds the app, creates an app-only ZIP and SHA-256 file, and runs
Sparkle's official `generate_appcast` to sign the ZIP and produce `dist/appcast.xml`.
It then verifies both against the app's actual public key without further Keychain
access. Existing feed entries are retained; delta updates are disabled. Packaging
uses Python 3 for this verification and only produces local files.

Verify the resulting package without private-key access:

```bash
python3 tests/verify_update_package.py --archive dist/USB-Image-Writer-for-Mac-1.1.1.zip
```

This checks the feed and archive against the embedded public key, their version
and URL metadata, framework symlinks, and rejection of modified files/wrong keys.

Keep `CFBundleVersion` strictly increasing for every release. Set both version
values explicitly for later releases, for example:

```bash
VERSION=1.1.2 BUILD=4 bash package.sh
```

To regenerate only the feed after changing release information:

```bash
bash tools/generate-appcast.sh
```

## Build a manual-install DMG

After packaging the ZIP, create a DMG containing the same app:

```bash
hdiutil create -volname "USB Image Writer" -srcfolder "USB Image Writer.app" -ov -format UDZO dist/USB-Image-Writer-for-Mac-1.1.1.dmg
(cd dist && shasum -a 256 USB-Image-Writer-for-Mac-1.1.1.dmg > USB-Image-Writer-for-Mac-1.1.1.dmg.sha256)
```

This DMG contains the app. Drag it into the Applications folder to install.
Do not run appcast generation again with multiple archives for the same build
unless you intend to change the update archive.

## Release format

Use three-component download versions and titles such as **USB Image Writer for Mac 1.1.1**.
New tags use `vX.Y.Z`; the historical `v1.1` tag is retained.

Every release has exactly five uploaded assets:

- `USB-Image-Writer-for-Mac-X.Y.Z.dmg`
- `USB-Image-Writer-for-Mac-X.Y.Z.dmg.sha256`
- `USB-Image-Writer-for-Mac-X.Y.Z.zip`
- `USB-Image-Writer-for-Mac-X.Y.Z.zip.sha256`
- `appcast.xml`

GitHub also supplies source archives automatically. Checksum files use archive basenames.
Release notes are English and use **What's new**, **Install and update**, and
**Assets and verification**, following an opening version and compatibility sentence.
Describe actual verification and any remaining hardware limitations.
The historical 1.1.0 feed selects its DMG; new releases select the ZIP.

## Publish a release

1. Build and test the exact app to distribute, including `--self-test`. Verify the
   generated feed points to the intended release tag and ZIP filename.
2. Create the GitHub release with English release notes. Upload the DMG for manual installation, the ZIP for Sparkle, and both SHA-256 files. Attach the unchanged signed `dist/appcast.xml` as a release snapshot.
3. Confirm the uploaded ZIP matches the local SHA-256 and is publicly downloadable.
4. Copy `dist/appcast.xml` to `appcast.xml`, commit it, and push it to `main`.
   Publish the feed **after** the archive, so clients never see a missing update.
5. Test from an older Sparkle-enabled build: check, download, install, relaunch,
   then check again to confirm it is up to date.

Do not edit a generated signed feed. Re-run the generation tool for any changes;
otherwise Sparkle will reject it. Keep the signing key backed up securely before
moving or erasing the signing Mac. Sparkle's `generate_keys -x` / `-f` support key
transfer; do not commit an exported private key.

## Forks and CI

Forks must use their own bundle ID, feed, signing key and release URLs. Obtain the
tools with `bash tools/fetch-sparkle.sh`, then use its `bin/generate_keys --account
<your-account>` to generate a separate Keychain key. Put only the public key in
`resources/sparkle-public-key.txt` (or set `SPARKLE_PUBLIC_ED_KEY`). Set:

- `BUNDLE_ID`: the fork's app ID.
- `SPARKLE_FEED_URL`: the fork's HTTPS appcast URL.
- `SPARKLE_KEY_ACCOUNT`: its Keychain signing account.
- `RELEASE_URL`: the HTTPS download directory for this version's archive.

For CI, `SPARKLE_PRIVATE_KEY_FILE` may name a securely supplied private-key file
instead of using the Keychain. The signature must still match the embedded public
key; a missing or mismatched signing key fails packaging. Keep secrets outside the
checkout and build artifacts.

Official references: [setup](https://sparkle-project.org/documentation/),
[programmatic integration](https://sparkle-project.org/documentation/programmatic-setup/),
[publishing](https://sparkle-project.org/documentation/publishing/).
