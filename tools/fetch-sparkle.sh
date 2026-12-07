#!/bin/bash
# Pinned upstream binary distribution, shared by the app build and release tools.
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.10.1
sha256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
archive="build/downloads/Sparkle-$version.tar.xz"
destination="$(pwd)/build/sparkle/$version"
mkdir -p build/downloads build/sparkle

if [ ! -f "$archive" ]; then
  download="$(mktemp "build/downloads/sparkle.XXXXXX")"
  trap 'rm -f "$download"' EXIT
  curl --fail --location --silent --show-error --retry 3 --proto '=https' --tlsv1.2 \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" \
    --output "$download"
  printf '%s  %s\n' "$sha256" "$download" | /usr/bin/shasum -a 256 -c - >&2
  mv "$download" "$archive"
fi
printf '%s  %s\n' "$sha256" "$archive" | /usr/bin/shasum -a 256 -c - >&2
if [ ! -f "$destination/.verified-$sha256" ]; then
  staging="$(mktemp -d "build/sparkle/extract.XXXXXX")"
  trap 'rm -rf "$staging"' EXIT
  tar -xJf "$archive" -C "$staging"
  touch "$staging/.verified-$sha256"
  rm -rf "$destination"
  mv "$staging" "$destination"
fi
printf '%s\n' "$destination"
