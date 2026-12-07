#!/bin/bash
# Builds Universal installers from the matching upstream BIOS components.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
for version in 4.07 6.03; do
  src="build/syslinux-$version"
  gen="build/syslinux-gen-$version"
  rm -rf "$src" "$gen"
  mkdir -p "$gen"
  tar -xJf "vendor/syslinux-$version.tar.xz" -C build
  patch -s -p1 -d "$src" < helpers/syslinux-4.07-aarch64.patch
  bios="$src"
  helper="build/syslinux-mac"
  if [ "$version" = 6.03 ]; then
    bios="$src/bios"
    helper="build/syslinux-mac-6.03"
  fi
  perl "$src/libinstaller/bin2c.pl" syslinux_bootsect < "$bios/core/ldlinux.bss" > "$gen/bootsect_bin.c"
  perl "$src/libinstaller/bin2c.pl" syslinux_ldlinux 512 < "$bios/core/ldlinux.sys" > "$gen/ldlinux_bin.c"
  perl "$src/libinstaller/bin2c.pl" syslinux_mbr < "$bios/mbr/mbr.bin" > "$gen/mbr_bin.c"
  for arch in arm64 x86_64; do
    /usr/bin/xcrun clang -arch "$arch" -mmacosx-version-min=12.0 -O2 -w -include sys/types.h \
      "-DSYSLINUX_VERSION=\"$version\"" \
      -I"$src/libinstaller" -I"$src/libfat" -o "$helper-$arch" helpers/syslinux-mac.c \
      "$src/libinstaller/syslxmod.c" "$src/libinstaller/fs.c" "$src/libinstaller/setadv.c" "$src"/libfat/*.c \
      "$gen/bootsect_bin.c" "$gen/ldlinux_bin.c" "$gen/mbr_bin.c"
  done
  /usr/bin/lipo -create "$helper-arm64" "$helper-x86_64" -output "$helper"
  echo "$helper"
done
