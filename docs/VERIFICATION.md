# Verification record

What has been checked, and what has not. Emulator results are kept separate from real-hardware results.

Test images: two Linux installer ISOs (about 5.9 GB, ISOLINUX 4.05). Both have an El Torito BIOS boot entry but no MBR or GPT — written with `dd` or Etcher, they don't boot from USB.

## Version 1.0 (build 1) — 2026-12-04

### Build and self-test

| Check | Result |
|---|---|
| Universal build (arm64 + x86_64), including the `syslinux-mac` helper | ✅ |
| `--self-test` (device guards, write + read-back, padding, analysis, compare ranges, authopen descriptor, deterministic MBR ID) | ✅ |
| `syslinux-mac mbr` output equals upstream SYSLINUX 4.07 `mbr.bin` | ✅ |

### Write as-is / Add USB boot sector

| Check | Result |
|---|---|
| As-is output is byte-identical to the ISO; SHA-256 matches the vendor checksum | ✅ |
| Boot-sector mode run twice → identical output; differences from the ISO only in bytes `0x000–0x1FF` plus zero padding | ✅ |
| QEMU (BIOS, USB booted as IDE hard disk): boot-sector images show the installer menu; original ISO and as-is copy don't | ✅ both ISOs |
| Real 32 GB USB stick from the UI: write, full read-back, SHA-256 match, eject | ✅ |

### FAT32 (like Rufus)

| Check | Result |
|---|---|
| Layout: MBR with SYSLINUX boot code, partition 1 active FAT32 named after the ISO label, SYSLINUX 4.07 boot sector, `ldlinux.sys` hidden + read-only | ✅ |
| Virtual disk (`--make-fat32-image`): 700 files read back and compared | ✅ |
| No macOS `._*` files left on the drive | ✅ |
| QEMU (BIOS, IDE hard disk): installer menu appears | ✅ |
| Real 32 GB USB stick from the UI: one password prompt, 700 files copied and verified, ejected | ✅ |
| Same stick re-checked read-only afterwards: all ISO and EFI files identical to the ISO | ✅ |
| Compared with a stick made by Rufus on Windows from the same ISO: every ISO and `EFI` file identical; `syslinux.cfg` identical; `ldlinux.sys` same SYSLINUX 4.07 build, differing only in its per-drive block map (68 bytes). Rufus additionally writes `[boot]/` and `autorun.*` | ✅ |

### Known issue

On one test Mac, after a CD-style image with the same volume label had been mounted, macOS refused to mount a FAT32 volume with that label under `/Volumes` ("disenter error 49,668"), even on new virtual disks. The app now mounts the drive at a private folder while writing, so writing is not affected; Finder may still not show the drive on that Mac until it restarts. The drive's contents are fine.

## Not yet verified

- Booting real PC hardware from a USB written by the app, and a complete installation.
- UEFI boot (FAT32 mode copies `EFI/` like Rufus, but it is untested).
