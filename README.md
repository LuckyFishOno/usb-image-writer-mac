# USB Image Writer for Mac

[繁體中文](README.zh-Hant.md)

A small native macOS app that writes ISO images to USB drives — including a **FAT32 mode**, so Linux installer ISOs that only boot from CD can boot from USB too.

![USB Image Writer](docs/screenshot-en.png)

## Why I built this

I needed a bootable USB stick from a Linux installer ISO, on a Mac.

- **balenaEtcher / `dd`** wrote it without errors — but the PC never showed the boot menu. On the Mac the stick appeared as a read-only disc that couldn't be renamed.
- **Rufus on Windows**, same ISO: it booted fine, and the stick was a normal, writable FAT32 drive.

The reason: many installer ISOs are bootable only as a **CD**. They have a CD boot record (El Torito) but no MBR boot code in the first sector. `dd` and Etcher copy the image byte for byte, so the stick has the same CD-only structure, and a PC booting it as a hard disk finds nothing to run. Rufus instead builds a FAT32 drive, copies the ISO's files and installs SYSLINUX.

I couldn't find a Mac app that does what Rufus does, so I wrote one.

## Write methods

| Method | What it does | Drive in Finder | Use it for |
|---|---|---|---|
| **Write image as-is** | Byte-for-byte copy, like `dd` / Etcher | Same as the image | Images that already boot from USB (`.img`, most modern ISOs) |
| **FAT32** — *recommended for compatible ISOLINUX ISOs* | MBR + FAT32 partition, copies ISO files (plus the `EFI` folder from its EFI boot image) and installs a compatible SYSLINUX boot loader | Normal writable drive | Linux ISOs that boot with ISOLINUX 3.x, 4.x or 6.03 |
| **Add USB boot sector** | Runs Syslinux `isohybrid` on a copy: adds an MBR, everything else stays byte for byte | Read-only disc | ISOLINUX ISOs, when you want the ISO kept unchanged |

The app inspects the image and recommends a method. **How was this detected?** shows the evidence (MBR / GPT signature, El Torito record, ISOLINUX version, volume label).

## Download

[**Download USB Image Writer 1.1.1 (.dmg)**](https://github.com/LuckyFishOno/usb-image-writer-mac/releases/download/v1.1.1/USB-Image-Writer-for-Mac-1.1.1.dmg)

Open the DMG and drag USB Image Writer into your Applications folder.

The app isn't notarized. The first time, right-click it → **Open**, or run:

```bash
xattr -dr com.apple.quarantine "/Applications/USB Image Writer.app"
```

Requires macOS 12 or later (Apple Silicon or Intel).

## Using it

1. Choose or drag in an image (`.iso`, `.img`, `.bin`, `.raw`).
2. Keep the recommended method, or pick another.
3. Choose the USB drive. Only external USB drives are listed; internal and startup disks never appear, and nothing is preselected.
4. Click **Erase and Write**, confirm, and enter your administrator password in the macOS dialog (the app never sees it).

Everything written is read back and compared before the drive is ejected.

- With an adjacent `.sha256` or `.md5` file (for example, `installer.iso.sha256`), the app checks the source before touching the drive. SHA-256 takes priority when both exist. A mismatch stops the write.
- The erase confirmation warns when a volume label in a recognized ISOLINUX or GRUB configuration differs from the image's volume label.
- macOS stays awake during the write. The window shows speed and estimated time for the current step, and the Dock icon shows overall progress. Allow macOS notifications to see when the write finishes.
- **Cancel Write** stops at the next safe point. If erasing or writing has started, rewrite the entire drive before using it.
- **Cancel Save** stops at the next safe point and cleans up the partial image.
- After verification, the window shows total time since confirmation and average write speed. The average includes flushing and excludes image preparation and read-back.
- The write window tracks preparation, writing, flushing, verification and ejection. If progress stalls for 30 seconds, keep the drive connected while macOS responds. Common disk errors include troubleshooting steps in the selected language.
- Choose **File › Open Log** to view diagnostics. The log rotates at 2 MiB and retains one previous copy.

Starting with version 1.1, use **USB Image Writer › Check for Updates…** to get
signed updates through Sparkle. **Automatically Check for Updates** controls the
daily checks; installing requires your confirmation and waits for USB operations
to finish. Version 1.0 users must install the first Sparkle-enabled version manually.

**Notes**

- If macOS asks, allow access to removable volumes. If writing is blocked, turn on the app under System Settings › Privacy & Security › Full Disk Access.

## Limitations

- Legacy BIOS boot is tested in QEMU. On a Transcend 8 GB drive, 700 files (5.93 GB) were independently read back and matched after an earlier verification-mount error. The revised mount handling passed virtual-image tests. Physical PC boot and UEFI boot remain unverified.
- FAT32 mode needs ISOLINUX 3.x, 4.x or 6.03 and no single file ≥ 4 GB. Other 6.x builds require matching boot components that are not bundled.
- Windows installer ISOs and Ventoy-style multi-boot are not supported.

## Building from source

Requires Xcode Command Line Tools.

```bash
bash build.sh       # → USB Image Writer.app (also builds the SYSLINUX helper)
bash package.sh     # → dist/ (release zip)
"./USB Image Writer.app/Contents/MacOS/USBImageWriter" --self-test
```

The first build downloads a checksum-pinned Sparkle framework. Packaging signed
updates requires the maintainer's signing key; see [update and release setup](docs/UPDATES.md).

Code style follows the [Airbnb Swift Style Guide](https://github.com/airbnb/swift), enforced with [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) (`.swiftformat`): run `swiftformat .` before committing.

Command-line options (`--inspect`, `--make-fat32-image`, `--compare`, …) are listed with `--help`. `tests/verify_boot.py` boots images in QEMU to check that the boot menu appears. Test results are in [docs/VERIFICATION.md](docs/VERIFICATION.md).

## License

[MIT](LICENSE). Bundled Syslinux components and installer helpers are GPL-2.0-or-later. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Not affiliated with Syslinux, Rufus or balenaEtcher.
