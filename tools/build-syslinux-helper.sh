#!/bin/bash
# Builds build/syslinux-mac (Universal) from vendor/syslinux-4.07.tar.xz + helpers/.
# Upstream sources are used unmodified except helpers/syslinux-4.07-aarch64.patch (one line, see the file).
set -euo pipefail
cd "$(dirname "$0")/.."
src=build/syslinux-4.07
rm -rf "$src"; mkdir -p build
tar -xJf vendor/syslinux-4.07.tar.xz -C build
patch -s -p1 -d "$src" < helpers/syslinux-4.07-aarch64.patch
gen=build/syslinux-gen; rm -rf "$gen"; mkdir -p "$gen"
perl "$src/libinstaller/bin2c.pl" syslinux_bootsect < "$src/core/ldlinux.bss" > "$gen/bootsect_bin.c"
perl "$src/libinstaller/bin2c.pl" syslinux_ldlinux 512 < "$src/core/ldlinux.sys" > "$gen/ldlinux_bin.c"
perl "$src/libinstaller/bin2c.pl" syslinux_mbr < "$src/mbr/mbr.bin" > "$gen/mbr_bin.c"
for arch in arm64 x86_64; do
  /usr/bin/xcrun clang -arch "$arch" -mmacosx-version-min=12.0 -O2 -w -include sys/types.h \
    -I"$src/libinstaller" -I"$src/libfat" -o "build/syslinux-mac-$arch" helpers/syslinux-mac.c \
    "$src/libinstaller/syslxmod.c" "$src/libinstaller/fs.c" "$src/libinstaller/setadv.c" "$src"/libfat/*.c \
    "$gen/bootsect_bin.c" "$gen/ldlinux_bin.c" "$gen/mbr_bin.c"
done
/usr/bin/lipo -create build/syslinux-mac-arm64 build/syslinux-mac-x86_64 -output build/syslinux-mac
echo build/syslinux-mac
