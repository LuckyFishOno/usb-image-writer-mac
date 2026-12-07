#!/bin/bash
# Builds the app (ad-hoc signed) and creates the release zip in dist/:
#   USB-Image-Writer-for-Mac-<version>.zip, checksum and signed appcast.xml
set -euo pipefail
cd "$(dirname "$0")"
bash build.sh
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' 'USB Image Writer.app/Contents/Info.plist')"
rm -rf dist; mkdir -p dist/stage
/usr/bin/ditto "USB Image Writer.app" "dist/stage/USB Image Writer.app"
(cd dist/stage && /usr/bin/ditto -c -k --norsrc --noextattr . "../USB-Image-Writer-for-Mac-$VERSION.zip")
rm -rf dist/stage
(cd dist && /usr/bin/shasum -a 256 "USB-Image-Writer-for-Mac-$VERSION.zip" > "USB-Image-Writer-for-Mac-$VERSION.zip.sha256")
bash tools/generate-appcast.sh
ls -la dist
