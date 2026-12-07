#!/bin/bash
# Generate locally; publishing the release and copying this feed to main are separate steps.
set -euo pipefail
cd "$(dirname "$0")/.."
sparkle="$(bash tools/fetch-sparkle.sh)"
app="USB Image Writer.app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app")"
public_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app")"
account="${SPARKLE_KEY_ACCOUNT:-io.github.luckyfishono.usb-image-writer-mac}"
release_url="${RELEASE_URL:-https://github.com/LuckyFishOno/usb-image-writer-mac/releases/download/v$version}"
[[ "$release_url" == https://* ]] || { echo 'RELEASE_URL must use HTTPS.' >&2; exit 1; }
signing=(--account "$account")
if [ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]; then
  signing=(--ed-key-file "$SPARKLE_PRIVATE_KEY_FILE")
else
  keychain_public_key="$("$sparkle/bin/generate_keys" --account "$account" -p)"
  [ "$keychain_public_key" = "$public_key" ] || {
    echo 'The signing key does not match SUPublicEDKey. See docs/UPDATES.md.' >&2; exit 1;
  }
fi
archive="dist/USB-Image-Writer-for-Mac-$version.zip"
cp appcast.xml dist/appcast.xml
"$sparkle/bin/generate_appcast" "${signing[@]}" --maximum-deltas 0 \
  --download-url-prefix "$release_url/" \
  --link "https://github.com/LuckyFishOno/usb-image-writer-mac/releases" dist
python3 tests/verify_update_package.py --archive "$archive"
