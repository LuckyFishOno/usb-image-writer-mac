# USB Image Writer for Mac

[English](README.md)

輕巧的 macOS 原生 App，把 ISO 映像寫入 USB。內建**和 Rufus 一樣的 FAT32 模式**，讓只能從光碟開機的 Linux 安裝 ISO 也能從 USB 開機。

![USB Image Writer](docs/screenshot-zh-Hant.png)

## 為什麼做這個

我需要在 Mac 上，用一個 Linux 安裝 ISO 做開機 USB。

- **balenaEtcher／`dd`**：寫入沒有任何錯誤，但電腦開機時就是不出現選單。插回 Mac，USB 顯示成唯讀光碟，連名稱都改不了。
- **Windows 上的 Rufus**，同一個 ISO：可以正常開機，USB 也是一般可讀寫的 FAT32。

原因是很多安裝 ISO 只能從**光碟**開機：裡面有光碟開機記錄（El Torito），第一個磁區卻沒有 MBR 開機碼。`dd` 和 Etcher 逐位元複製，USB 也就只有光碟用的結構，電腦把它當硬碟開機時找不到東西可執行。Rufus 則是建立 FAT32、複製 ISO 裡的檔案，再裝上 SYSLINUX。

我找不到能做到 Rufus 這件事的 Mac App，所以自己寫了一個。

## 寫入方式

| 方式 | 做什麼 | Finder 中的 USB | 適合 |
|---|---|---|---|
| **完整複製映像** | 逐位元複製，和 `dd`／Etcher 相同 | 和映像相同 | 本來就能從 USB 開機的映像（`.img`、多數新版 ISO） |
| **FAT32（和 Rufus 相同）**：*ISOLINUX ISO 建議使用* | MBR + FAT32 分割區，複製 ISO 裡所有檔案（加上 EFI 開機映像裡的 `EFI` 資料夾），安裝 SYSLINUX 4.07 | 一般可讀寫的 USB | 以 ISOLINUX 3.x／4.x 開機的 Linux ISO |
| **補上 USB 開機區** | 對副本執行 Syslinux `isohybrid`：只加上 MBR，其餘逐位元不變 | 唯讀光碟 | 想讓 ISO 內容保持原樣的 ISOLINUX ISO |

App 會先檢查映像並建議寫入方式，點「**怎麼判斷的？**」可以看到依據（MBR／GPT 簽章、El Torito 記錄、ISOLINUX 版本、卷標）。

## 下載

到 [Releases](https://github.com/LuckyFishOno/usb-image-writer-mac/releases) 下載 zip，解壓縮後把 App 移到「應用程式」。

App 沒有經過 Apple 公證。第一次開啟請按右鍵 →「**打開**」，或執行：

```bash
xattr -dr com.apple.quarantine "/Applications/USB Image Writer.app"
```

需要 macOS 12 以上（Apple Silicon 或 Intel）。

## 使用方式

1. 選擇或拖入映像檔（`.iso`、`.img`、`.bin`、`.raw`）。
2. 使用建議的寫入方式，或自行選擇。
3. 選擇 USB。清單只列出外接 USB，內建磁碟與開機磁碟不會出現，也不會預先選好。
4. 按「**清除並寫入**」並確認，然後在 macOS 視窗輸入管理者密碼（App 看不到密碼）。

寫入的內容會全部讀回比對，通過後才退出 USB。

**注意**

- FAT32 模式的 USB 名稱會設成 ISO 的卷標。**請不要改名**，安裝程式常靠這個名稱找檔案。
- macOS 詢問時請允許存取卸除式卷宗。如果寫入被擋，請到「系統設定 › 隱私權與安全性 › 完整磁碟取用權限」打開本 App。

## 限制

- 已測試 Legacy BIOS 開機（QEMU 與實體 USB），UEFI 尚未測試。
- FAT32 模式需要 ISOLINUX 3.x／4.x，而且單一檔案不能 ≥ 4 GB。
- 不支援 Windows 安裝 ISO，也不是 Ventoy 式的多系統開機。

## 自行建置

需要 Xcode Command Line Tools。

```bash
bash build.sh       # → USB Image Writer.app（同時建置 SYSLINUX 輔助程式）
bash package.sh     # → dist/（發佈用 zip）
"./USB Image Writer.app/Contents/MacOS/USBImageWriter" --self-test
```

程式風格遵循 [Airbnb Swift Style Guide](https://github.com/airbnb/swift)，由 [SwiftFormat](https://github.com/nicklockwood/SwiftFormat)（`.swiftformat`）套用：提交前請執行 `swiftformat .`。

指令列選項（`--inspect`、`--make-fat32-image`、`--compare`…）可用 `--help` 查看。`tests/verify_boot.py` 會用 QEMU 開機，確認開機選單有出現。測試紀錄見 [docs/VERIFICATION.md](docs/VERIFICATION.md)。

## 授權

[MIT](LICENSE)。隨附的 Syslinux 元件（`isohybrid.pl`、由 SYSLINUX 4.07 建置的 `syslinux-mac` 輔助程式，以及它們的原始碼封存）採 GPL-2.0-or-later，見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

本專案與 Syslinux、Rufus、balenaEtcher 無關。
