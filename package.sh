#!/bin/bash
# Builds the app (ad-hoc signed) and creates the release zip in dist/:
#   USB-Image-Writer-for-Mac-<version>.zip   the app plus README and LICENSE
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0}"
export VERSION
bash build.sh
rm -rf dist; mkdir -p dist/stage
cp -R "USB Image Writer.app" README.md README.zh-Hant.md LICENSE THIRD_PARTY_NOTICES.md dist/stage/
(cd dist/stage && /usr/bin/ditto -c -k --norsrc --noextattr . "../USB-Image-Writer-for-Mac-$VERSION.zip")
rm -rf dist/stage
(cd dist && /usr/bin/shasum -a 256 "USB-Image-Writer-for-Mac-$VERSION.zip" > "USB-Image-Writer-for-Mac-$VERSION.zip.sha256")
ls -la dist
