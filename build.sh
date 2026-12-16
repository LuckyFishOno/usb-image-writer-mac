#!/bin/bash
# Builds "USB Image Writer.app" (Universal: arm64 + x86_64) with a local ad-hoc signature.
# Requires Xcode Command Line Tools; downloads a checksum-pinned Sparkle release on first build.
# Override BUNDLE_ID, VERSION, BUILD, SIGN_IDENTITY or SPARKLE_* through the environment.
set -euo pipefail
cd "$(dirname "$0")"
BUNDLE_ID="${BUNDLE_ID:-io.github.luckyfishono.usb-image-writer-mac}"
# "-" = ad-hoc. A real identity (e.g. "Apple Development: …") keeps macOS privacy grants across rebuilds.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
VERSION="${VERSION:-1.1}"
BUILD="${BUILD:-2}"
SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-https://raw.githubusercontent.com/LuckyFishOno/usb-image-writer-mac/main/appcast.xml}"
SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-$(cat resources/sparkle-public-key.txt)}"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo 'VERSION must be a numeric release version.' >&2; exit 1; }
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo 'BUILD must be a positive, increasing integer.' >&2; exit 1; }
[[ "$SPARKLE_FEED_URL" == https://* ]] || { echo 'SPARKLE_FEED_URL must use HTTPS.' >&2; exit 1; }
[[ "$(printf '%s' "$SPARKLE_PUBLIC_ED_KEY" | /usr/bin/base64 -D | wc -c | tr -d ' ')" == 32 ]] || {
  echo 'SPARKLE_PUBLIC_ED_KEY must be a base64-encoded Ed25519 public key.' >&2; exit 1;
}
sparkle="$(bash tools/fetch-sparkle.sh)"
app="$(pwd)/USB Image Writer.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" build
/usr/bin/ditto "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp "$sparkle/LICENSE" "$app/Contents/Resources/LICENSE.sparkle"
# Sign nested code inside-out, preserving the upstream helpers' entitlements.
framework="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
for component in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app; do
  /usr/bin/codesign --force --sign "$SIGN_IDENTITY" --preserve-metadata=entitlements "$framework/$component"
done
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$app/Contents/Frameworks/Sparkle.framework"
bash tools/build-syslinux-helper.sh
cp vendor/isohybrid.pl vendor/COPYING.syslinux vendor/syslinux-6.03.tar.xz vendor/syslinux-4.07.tar.xz vendor/SOURCES.md "$app/Contents/Resources/"
cp helpers/syslinux-mac.c helpers/syslinux-4.07-aarch64.patch "$app/Contents/Resources/"
cp build/syslinux-mac build/syslinux-mac-6.03 "$app/Contents/Resources/"
cp build/syslinux-6.03/bios/com32/elflink/ldlinux/ldlinux.c32 "$app/Contents/Resources/ldlinux-6.03.c32"
for helper in syslinux-mac syslinux-mac-6.03; do
  /usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$app/Contents/Resources/$helper"
done
cp LICENSE THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"
cp resources/AppIcon.icns "$app/Contents/Resources/"

for arch in arm64 x86_64; do
  /usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O -whole-module-optimization -target "$arch-apple-macos12.0" \
    -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    USBImageWriter.swift Sources/*.swift -o "build/USBImageWriter-$arch"
done
/usr/bin/lipo -create build/USBImageWriter-arm64 build/USBImageWriter-x86_64 -output "$app/Contents/MacOS/USBImageWriter"

# Localizations: lets macOS show system panels in the matching language.
mkdir -p "$app/Contents/Resources/en.lproj" "$app/Contents/Resources/zh-Hant.lproj"
cat > "$app/Contents/Resources/en.lproj/InfoPlist.strings" <<'EOF'
"NSRemovableVolumesUsageDescription" = "Reads the image you choose and writes it to the USB drive you confirm.";
EOF
cat > "$app/Contents/Resources/zh-Hant.lproj/InfoPlist.strings" <<'EOF'
"NSRemovableVolumesUsageDescription" = "讀取你選擇的映像檔，並寫入你確認的 USB。";
EOF

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hant</string></array>
<key>CFBundleExecutable</key><string>USBImageWriter</string>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
<key>CFBundleName</key><string>USB Image Writer</string>
<key>CFBundleDisplayName</key><string>USB Image Writer</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${VERSION}</string>
<key>CFBundleVersion</key><string>${BUILD}</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>MIT License. Includes Syslinux components (GPL-2.0-or-later).</string>
<key>NSRemovableVolumesUsageDescription</key><string>Reads the image you choose and writes it to the USB drive you confirm.</string>
</dict></plist>
PLIST
/usr/bin/plutil -insert SUFeedURL -string "$SPARKLE_FEED_URL" "$app/Contents/Info.plist"
/usr/bin/plutil -insert SUPublicEDKey -string "$SPARKLE_PUBLIC_ED_KEY" "$app/Contents/Info.plist"
/usr/bin/plutil -insert SUEnableAutomaticChecks -bool YES "$app/Contents/Info.plist"
/usr/bin/plutil -insert SUAllowsAutomaticUpdates -bool NO "$app/Contents/Info.plist"
/usr/bin/plutil -insert SUAutomaticallyUpdate -bool NO "$app/Contents/Info.plist"
/usr/bin/plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$app/Contents/Info.plist"
/usr/bin/plutil -insert SURequireSignedFeed -bool YES "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$app"
/usr/bin/codesign --verify --deep --strict "$app"
echo "$app"
