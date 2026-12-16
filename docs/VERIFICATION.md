# Verification record

What has been checked, and what has not. Emulator results are kept separate from real-hardware results.

Test images: two Linux installer ISOs (about 5.9 GB, ISOLINUX 4.05). Both have an El Torito BIOS boot entry but no MBR or GPT — written with `dd` or Etcher, they don't boot from USB.

## Version 1.1.0 (build 2; embedded app version 1.1) — 2026-12-05

Initial local verification of version 1.1.

| Check | Result |
|---|---|
| Universal app + Sparkle 2.10.1, nested code signatures and framework loading | ✅ |
| `--self-test`, including checks blocked while writing and installation deferred until idle | ✅ |
| Isolated local update: detect 1.1 from build 1, download, install, relaunch into build 2, then report up to date | ✅ Standard Sparkle UI, temporary app ID/key, loopback server |
| Modified signed feed rejected by the actual updater | ✅ Update Error: improperly signed feed |
| Public-key package verifier: feed/ZIP signatures, metadata, framework symlinks, tampered feed/ZIP and wrong-key rejection | ✅ Final production-key package and temporary-key fixture; ZIP SHA-256 also verified |
| Hybrid regression against version 1.0 | ✅ Identical SHA-256 |
| FAT32 virtual image | ✅ 700 files copied and read back |
| QEMU BIOS-HDD regression: hybrid / FAT32 reach menu; original ISO control does not | ✅ 3/3 |
| Simplified FAT32 title and description, zh-Hant / en previews | ✅ Both rendered and inspected |
| Write safeguards | ✅ SHA-256/MD5 fixtures, mismatch rejected before write, cancellation before erase and during raw and virtual FAT32 copy, and no cancellation after verified completion |
| Boot label inspection | ✅ ISOLINUX and GRUB parser fixtures and read-only inspection of ISO boot settings |
| Transfer speed, remaining time and cancellation affordance | ✅ Inspected English and Traditional Chinese write previews |
| FAT32 with ISOLINUX 6.03 | ✅ Upstream BIOS fixture, matching `ldlinux.sys` and `ldlinux.c32`, file read-back passed and QEMU reached its COM32 menu |

The signed ZIP/feed result above covers the earlier Sparkle package. On physical
USB hardware, version 1.1 still needs verification of write/cancel, idle-sleep
prevention, Dock progress and macOS notification delivery. Physical PC
boot/install and UEFI are unverified.

### Follow-up review on 2026-12-06

- FAT32 preflight now selects `isolinux.cfg` from the regular files that will be copied. Tests covered uppercase paths, a skipped symbolic link, and a directory in place of a configuration file. A bootable test ISO with a directory named `syslinux.cfg` at its root was rejected before partitioning, and the incomplete output image was removed.
- Saved-image operations recheck the virtual device identity and its backing image. Both cancellation and successful completion were exercised on attached disk images.
- Both Universal installers and the app rebuilt and passed signature verification. QEMU BIOS tests reached the menu with legacy FAT32 (700 files verified), FAT32 using 6.03 (6 files verified), and hybrid output. The original ISO control did not reach the menu. The hybrid SHA-256 matched the previous build.
- macOS reported the expected idle-sleep assertion in an isolated check and released it on request. The built-in tests passed for checksum handling, cancellation and deferred update installation. Sparkle package verification also passed using a temporary test signing key.

### Whole-project regression on 2026-12-06

| Area | Evidence |
|---|---|
| Disk selection | The live startup volume resolved to its backing disk. Fixtures covered two APFS backing stores, missing store information and a partially resolved store list. Unresolved cases stopped the operation. The read-only CLI rejected the internal disk. |
| Capacity and comparison | CLI and UI use the same capacity estimate. Tests covered exact sector fit, sector padding, hybrid cylinder padding and an already prepared hybrid. A two-byte target compared with a three-byte reference returned exit code 2. A larger target containing the full reference passed. A fragmented difference report retained the first 50 ranges and counted all differences. |
| Image output and BIOS boot | The exact output matched the source digest and the hybrid output matched the previous build. QEMU reached the menu for hybrid, legacy FAT32 and 6.03 FAT32. The exact copy of the CD-only ISO served as a negative control. |
| Interface | Rendered six window states in English and Traditional Chinese. The Windows example uses the same FAT32 eligibility check as a selected ISO. Preview export reports a failure for an unwritable destination. |
| Distribution | Tested the complete packaging script in an isolated build with a temporary signing key. Checked the ZIP checksum, the unpacked app signature and its self-test. The feed and archive checks also run with Python optimization enabled. |

### Release package verification on 2026-12-07

Rebuilt version 1.1 with the production Sparkle signing key and verified the
feed and ZIP signatures, ZIP SHA-256, and the extracted Universal app's code
signature and self-test.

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

### FAT32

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

## Transcend 8 GB FAT32 file-copy benchmark — 2026-12-16

A standalone Swift harness ran the previous and revised `copyFile` implementations
against temporary directories on the existing FAT32 volume. Each run copied
32 files of 64 KiB each. Elapsed time includes sync and normal unmount.
After each remount, all files matched the source byte for byte. Verification
and cleanup were outside the timing window.

| Run order | Previous | Revised |
| --- | ---: | ---: |
| 1 | 6.320 s | |
| 2 | | 4.819 s |
| 3 | | 4.934 s |
| 4 | 7.340 s | |

Mean elapsed time fell from 6.83 to 4.88 seconds (29%). A separate 64 MiB
single-file run took 18.93 seconds with the revised code and passed read-back.
An earlier 128-file trial was excluded because Spotlight blocked unmount.
These timings cover file copying on this drive only. No physical drive was
repartitioned or used for raw writes. A virtual SYSLINUX 6.03 FAT32 image
passed all six file comparisons, and the virtual cancellation test passed.

## Local UI and recovery build — 2026-12-16

- The built-in tests check Traditional Chinese and English messages for disk error `-69888`, POSIX I/O errors and timeouts. They also check the raw write, flush and read-back sequence using a temporary file.
- Simulated device loss before erasure and after writing started prevented further operations. A simulated removal after successful verification did not flag a disconnect. Physical removal under load and a stalled kernel I/O call were not tested.
- Cancellation of image saves, temporary output cleanup, late cancellation rejection, speed smoothing and log rotation passed. The FAT32 virtual fixture passed cancellation and a separate complete six-file read-back.
- Generated Traditional Chinese and English previews for writing, saving and completion. Preview throughput and time values are illustrative.

## Not yet verified

- Booting real PC hardware from a USB written by the app, and a complete installation.
- UEFI boot (FAT32 mode copies `EFI/` like Rufus, but it is untested).
