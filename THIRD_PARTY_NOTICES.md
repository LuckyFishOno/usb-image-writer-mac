# Third-party notices

The MIT license in [LICENSE](LICENSE) covers this project's own code. It does not apply to the components below.

vendor/isohybrid.pl and vendor/syslinux-6.03.tar.xz are from Syslinux 6.03
by H. Peter Anvin and contributors, licensed under the GNU General Public
License version 2 or later (vendor/COPYING.syslinux). They are distributed
unmodified, and the app runs isohybrid.pl as a separate program.

helpers/syslinux-mac.c and the syslinux-mac program built from it are
licensed under the GNU General Public License version 2 or later. The program
is linked with the SYSLINUX 4.07 installer and libfat sources from
vendor/syslinux-4.07.tar.xz (H. Peter Anvin, Intel Corporation and
contributors; GPL version 2 or later), with the one-line build fix in
helpers/syslinux-4.07-aarch64.patch. tools/build-syslinux-helper.sh rebuilds
it. The app runs it as a separate program.

Details, download sources and checksums: [vendor/SOURCES.md](vendor/SOURCES.md). GPL text: [vendor/COPYING.syslinux](vendor/COPYING.syslinux).
