#!/bin/bash
# Builds "USB Image Writer.app" (Universal: arm64 + x86_64) with a local ad-hoc signature.
# Requires Xcode Command Line Tools. Override BUNDLE_ID, VERSION, BUILD or SIGN_IDENTITY through the environment.
set -euo pipefail
cd "$(dirname "$0")"
BUNDLE_ID="${BUNDLE_ID:-io.github.luckyfishono.usb-image-writer-mac}"
# "-" = ad-hoc. A real identity (e.g. "Apple Development: …") keeps macOS privacy grants across rebuilds.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
VERSION="${VERSION:-1.0}"
BUILD="${BUILD:-1}"
app="$(pwd)/USB Image Writer.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build
bash tools/build-syslinux-helper.sh
cp vendor/isohybrid.pl vendor/COPYING.syslinux vendor/syslinux-6.03.tar.xz vendor/syslinux-4.07.tar.xz vendor/SOURCES.md "$app/Contents/Resources/"
cp helpers/syslinux-mac.c helpers/syslinux-4.07-aarch64.patch "$app/Contents/Resources/"
cp build/syslinux-mac "$app/Contents/Resources/syslinux-mac"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$app/Contents/Resources/syslinux-mac"
cp LICENSE THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"
cp resources/AppIcon.icns "$app/Contents/Resources/"

for arch in arm64 x86_64; do
  /usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O -target "$arch-apple-macos12.0" \
    USBImageWriter.swift -o "build/USBImageWriter-$arch"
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
<key>NSHumanReadableCopyright</key><string>MIT License. Includes Syslinux isohybrid.pl and SYSLINUX 4.07 (GPL-2.0-or-later).</string>
<key>NSRemovableVolumesUsageDescription</key><string>Reads the image you choose and writes it to the USB drive you confirm.</string>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$app"
echo "$app"
