# Third-party notices

The MIT license in [LICENSE](LICENSE) covers this project's own code. It does not apply to the components below.

vendor/isohybrid.pl and vendor/syslinux-6.03.tar.xz are from Syslinux 6.03
by H. Peter Anvin and contributors, licensed under the GNU General Public
License version 2 or later (vendor/COPYING.syslinux). They are distributed
unmodified, and the app runs isohybrid.pl as a separate program.

helpers/syslinux-mac.c and both installer programs built from it are licensed
under the GNU General Public License version 2 or later. Each program links to
the corresponding SYSLINUX 4.07 or 6.03 installer and libfat sources from the
bundled archives (H. Peter Anvin, Intel Corporation and contributors), with the
one-line build fix in helpers/syslinux-4.07-aarch64.patch. The 6.03 BIOS module
`ldlinux-6.03.c32` comes from the same 6.03 archive. The app runs the helpers as
separate programs. `tools/build-syslinux-helper.sh` rebuilds both.

Details, download sources and checksums: [vendor/SOURCES.md](vendor/SOURCES.md). GPL text: [vendor/COPYING.syslinux](vendor/COPYING.syslinux).

## Sparkle 2.10.1

The app embeds the unmodified Sparkle update framework from
[sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1).
Sparkle is MIT licensed and includes additional BSD and other permissive notices.
The complete upstream license and bundled component notices are included in the
app at `Contents/Resources/LICENSE.sparkle`.
