# Syslinux upstream sources

## Syslinux 6.03 (hybrid mode and FAT32 installer for ISOLINUX 6.03)

- Project: Syslinux 6.03, H. Peter Anvin and contributors.
- Release archive: https://www.kernel.org/pub/linux/utils/boot/syslinux/syslinux-6.03.tar.xz
- Upstream SHA listing: https://www.kernel.org/pub/linux/utils/boot/syslinux/sha256sums.asc
- SHA-256: `26d3986d2bea109d5dc0e4f8c4822a459276cf021125e8c9f23c3cca5d8c850e`
- Downloaded and compared with the upstream HTTPS SHA listing on 2026-12-04. PGP signature was not independently verified.
- Bundled `isohybrid.pl` is the unmodified `syslinux-6.03/bios/utils/isohybrid.pl` from this archive; it contains the upstream MBR templates.
- `COPYING.syslinux` is the archive's top-level COPYING (GPL version 2). The script permits GPL version 2 or later.
- `syslinux-6.03.tar.xz` is the complete corresponding upstream source archive, also bundled in the App resources.
- See `utils/isohybrid.in`, `mbr/isohdpfx.S` and the build files in the archive for the script/template sources.
- `syslinux-mac-6.03` uses this archive's `libinstaller/` and `libfat/` along with the prebuilt BIOS boot sector, load image and MBR in `bios/`. The bundled `ldlinux-6.03.c32` is `bios/com32/elflink/ldlinux/ldlinux.c32` from the same archive. The helper build applies the same one-line Apple Silicon fix as for 4.07.

## SYSLINUX 4.07 (FAT32 mode)

- Release archive: https://www.kernel.org/pub/linux/utils/boot/syslinux/4.xx/syslinux-4.07.tar.xz
- SHA-256: `8e228c34b8a98166a4d42bf0c8ad0ff767ea9ff38dc03b6543248944be6e1887`
- Downloaded from kernel.org on 2026-12-04. PGP signature was not independently verified.
- 4.07 is the version Rufus installs for ISOLINUX 4.x ISOs; `ldlinux.sys` must match the ISO's 4.x `.c32` modules.
- `helpers/syslinux-mac.c` (GPL-2.0-or-later) is compiled with the archive's unmodified `libinstaller/` (`syslxmod.c`, `fs.c`, `setadv.c`) and `libfat/` sources, and with `bootsect`, `ldlinux.sys` and `mbr.bin` embedded through the archive's `bin2c.pl` (`tools/build-syslinux-helper.sh`).
- `helpers/syslinux-4.07-aarch64.patch` is the only change: `libinstaller/syslxint.h` treats `__aarch64__` like x86 for unaligned little-endian access, so the helper builds for Apple Silicon.

The locally written macOS UI and worker are in `USBImageWriter.swift` and `Sources/`. They invoke the bundled Perl utility and the installer for the selected version as separate processes.
