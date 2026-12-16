# USB Image Writer for Mac

[English](README.md)

輕巧的 macOS 原生 App，把 ISO 映像寫入 USB。內建 **FAT32 模式**，讓只能從光碟開機的 Linux 安裝 ISO 也能從 USB 開機。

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
| **FAT32**：*相容的 ISOLINUX ISO 建議使用* | 建立 MBR 與 FAT32 分割區，複製 ISO 檔案（加上 EFI 開機映像裡的 `EFI` 資料夾），並安裝相容的 SYSLINUX | 一般可讀寫的 USB | 以 ISOLINUX 3.x、4.x 或 6.03 開機的 Linux ISO |
| **補上 USB 開機區** | 對副本執行 Syslinux `isohybrid`：只加上 MBR，其餘逐位元不變 | 唯讀光碟 | 想讓 ISO 內容保持原樣的 ISOLINUX ISO |

App 會先檢查映像並建議寫入方式，點「**怎麼判斷的？**」可以看到依據（MBR／GPT 簽章、El Torito 記錄、ISOLINUX 版本、卷標）。

## 下載

[**下載 USB Image Writer 1.1.1（.dmg）**](https://github.com/LuckyFishOno/usb-image-writer-mac/releases/download/v1.1.1/USB-Image-Writer-for-Mac-1.1.1.dmg)

開啟 DMG，將 USB Image Writer 拖到「應用程式」資料夾。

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

- 映像旁有 `.sha256` 或 `.md5` 檔（例如 `installer.iso.sha256`）時，App 會先核對校驗碼再動到 USB。兩種檔案都有時優先使用 SHA-256，校驗碼不符就停止。
- 如果在可辨識的 ISOLINUX 或 GRUB 設定中找到與映像卷標不同的名稱，確認清除前會顯示提醒。
- 寫入期間會防止 Mac 因閒置而睡眠。視窗顯示目前階段的速度與預估剩餘時間，Dock 圖示顯示整體進度。允許 macOS 通知後，即可收到寫入完成通知。
- 按「**取消寫入**」會等到可安全停止時停止。如果已開始清除或寫入，請完整重寫 USB 後再使用。
- 另存映像時按「**取消另存**」，程式會在下一個可安全停止的時點清理未完成的輸出檔。
- 寫入完成後會顯示總耗時與平均寫入速度。總耗時從確認寫入起算，平均速度包含寫入與同步等待，排除準備映像及讀回驗證。
- 寫入視窗依序顯示準備、寫入、同步、驗證和退出。若 30 秒未更新進度，請保持連接，等候系統回應。常見磁碟錯誤會依介面語言顯示原因與處理建議。
- 從「**檔案 › 開啟日誌**」查看操作紀錄。日誌達 2 MiB 時輪替，另保留上一份。

1.1 版起可用「**USB Image Writer › 檢查更新…**」取得經 Sparkle 簽章驗證的更新。
「**自動檢查更新**」可開關每日檢查；安裝需要你確認，並會等 USB 作業完成才重新啟動。
1.0 版使用者需要先手動安裝一次含 Sparkle 的新版。

**注意**

- macOS 詢問時請允許存取卸除式卷宗。如果寫入被擋，請到「系統設定 › 隱私權與安全性 › 完整磁碟取用權限」打開本 App。

## 限制

- 已在 QEMU 測試 Legacy BIOS 開機。Transcend 8GB 曾因驗證掛載位置而報錯，後續獨立讀回 700 個檔案（5.93 GB）全部相符；修正後的掛載流程已通過虛擬映像測試。實體 PC 開機及 UEFI 開機尚未驗證。
- FAT32 模式需要 ISOLINUX 3.x、4.x 或 6.03，單一檔案須小於 4 GB。其他 6.x 版本需要對應的開機元件。
- 不支援 Windows 安裝 ISO，也不是 Ventoy 式的多系統開機。

## 自行建置

需要 Xcode Command Line Tools。

```bash
bash build.sh       # → USB Image Writer.app（同時建置 SYSLINUX 輔助程式）
bash package.sh     # → dist/（發佈用 zip）
"./USB Image Writer.app/Contents/MacOS/USBImageWriter" --self-test
```

第一次建置會下載並核對固定版本 Sparkle 的 SHA-256。打包更新需要維護者的簽章私鑰，
詳見[更新與發佈設定](docs/UPDATES.md)。

程式風格遵循 [Airbnb Swift Style Guide](https://github.com/airbnb/swift)，由 [SwiftFormat](https://github.com/nicklockwood/SwiftFormat)（`.swiftformat`）套用：提交前請執行 `swiftformat .`。

指令列選項（`--inspect`、`--make-fat32-image`、`--compare`…）可用 `--help` 查看。`tests/verify_boot.py` 會用 QEMU 開機，確認開機選單有出現。測試紀錄見 [docs/VERIFICATION.md](docs/VERIFICATION.md)。

## 授權

[MIT](LICENSE)。隨附的 Syslinux 元件及安裝輔助程式採 GPL-2.0-or-later，見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

本專案與 Syslinux、Rufus、balenaEtcher 無關。
