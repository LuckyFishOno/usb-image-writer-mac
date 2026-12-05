# USB Image Writer for Mac

[繁體中文](README.zh-Hant.md)

A small native macOS app that writes ISO images to USB drives — including a **Rufus-style FAT32 mode**, so Linux installer ISOs that only boot from CD can boot from USB too.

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
| **FAT32 (like Rufus)** — *recommended for ISOLINUX ISOs* | MBR + FAT32 partition, copies every file from the ISO (plus the `EFI` folder from its EFI boot image), installs SYSLINUX 4.07 | Normal writable drive | Linux ISOs that boot with ISOLINUX 3.x / 4.x |
| **Add USB boot sector** | Runs Syslinux `isohybrid` on a copy: adds an MBR, everything else stays byte for byte | Read-only disc | ISOLINUX ISOs, when you want the ISO kept unchanged |

The app inspects the image and recommends a method. **How was this detected?** shows the evidence (MBR / GPT signature, El Torito record, ISOLINUX version, volume label).

## Download

Get the zip from [Releases](https://github.com/LuckyFishOno/usb-image-writer-mac/releases), unzip it and move the app to Applications.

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

**Notes**

- In FAT32 mode the drive is named after the ISO's volume label. **Don't rename it** — installers often find their files by that label.
- If macOS asks, allow access to removable volumes. If writing is blocked, turn on the app under System Settings › Privacy & Security › Full Disk Access.

## Limitations

- Legacy BIOS boot is tested (QEMU and a real USB stick). UEFI is not tested.
- FAT32 mode needs ISOLINUX 3.x / 4.x and no single file ≥ 4 GB.
- Windows installer ISOs and Ventoy-style multi-boot are not supported.

## Building from source

Requires Xcode Command Line Tools.

```bash
bash build.sh       # → USB Image Writer.app (also builds the SYSLINUX helper)
bash package.sh     # → dist/ (release zip)
"./USB Image Writer.app/Contents/MacOS/USBImageWriter" --self-test
```

Code style follows the [Airbnb Swift Style Guide](https://github.com/airbnb/swift), enforced with [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) (`.swiftformat`): run `swiftformat .` before committing.

Command-line options (`--inspect`, `--make-fat32-image`, `--compare`, …) are listed with `--help`. `tests/verify_boot.py` boots images in QEMU to check that the boot menu appears. Test results are in [docs/VERIFICATION.md](docs/VERIFICATION.md).

## License

[MIT](LICENSE). Bundled Syslinux components (`isohybrid.pl`, the `syslinux-mac` helper built from SYSLINUX 4.07, and their source archives) are GPL-2.0-or-later — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Not affiliated with Syslinux, Rufus or balenaEtcher.
