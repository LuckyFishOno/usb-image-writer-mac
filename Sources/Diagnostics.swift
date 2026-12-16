import Foundation

struct DriveDisconnected: LocalizedError {
  var errorDescription: String? {
    t("USB 已中斷連線或被更換。等作業停止後，重新接上原本的隨身碟並確認裝置。",
      "The USB drive disconnected or changed. Once the operation stops, reconnect and check the original drive.")
  }
}

/// Keep the underlying diagnostic in the log. Show the actionable cause in the app's language.
func userMessage(_ error: Error) -> String {
  let raw = error.localizedDescription
  if error is PermissionBlocked || error is DriveDisconnected { return raw }
  let ns = error as NSError
  let posix = ns.domain == NSPOSIXErrorDomain ? ns : ns.userInfo[NSUnderlyingErrorKey] as? NSError
  let code = posix?.domain == NSPOSIXErrorDomain ? posix?.code : nil
  let text = raw.lowercased()
  let diskCode = raw.range(of: #"(?<!\d)-\d{4,6}(?!\d)"#, options: .regularExpression).map { String(raw[$0]) }
  let advice: String
  if diskCode == "-69888" || text.contains("couldn't unmount") || text.contains("failed to unmount") ||
    code == Int(EBUSY) || text.contains("resource busy") {
    advice = t("磁碟可能正被使用，無法卸載。關閉存取該磁碟的檔案、Finder 視窗和終端機，稍候再試。",
               "The disk may be in use and could not be unmounted. Close files, Finder windows and terminals using it, then retry.")
  } else if code == Int(ENOSPC) || ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError ||
              text.contains("no space left") {
    advice = t("儲存空間不足。檢查 Mac 暫存空間和目的磁碟容量，再重試。",
               "Storage is full. Check free space on the Mac and the destination drive, then retry.")
  } else if code == Int(EROFS) || text.contains("read-only file system") {
    advice = t("目的磁碟唯讀。檢查防寫開關，或改用可寫入的磁碟。",
               "The destination is read-only. Check the write-protect switch or choose a writable drive.")
  } else if code == Int(ENXIO) || code == Int(ENODEV) || text.contains("device not configured") {
    advice = t("找不到裝置。確認來源和目的磁碟都已連接，再重新選取。",
               "A device is unavailable. Check both drives and select them again.")
  } else if code == Int(EIO) || text.contains("input/output error") || text.contains("usb 讀回失敗") ||
              text.contains("reading back from the usb drive failed") || text.contains("usb 同步失敗") ||
              text.contains("could not flush the usb drive") {
    advice = t("磁碟讀寫失敗。檢查連線，改接另一個 USB 埠。若仍失敗，請換一顆隨身碟。",
               "Disk I/O failed. Check the connection and try another USB port. If it persists, try a different drive.")
  } else if code == Int(EACCES) || code == Int(EPERM) || text.contains("permission denied") || text.contains("operation not permitted") {
    advice = t("macOS 拒絕存取。請檢查檔案權限與「隱私權與安全性」中的檔案和檔案夾設定。",
               "macOS denied access. Check file permissions and Files and Folders in Privacy & Security.")
  } else if code == Int(ETIMEDOUT) || text.contains("timed out") || text.contains("等候逾時") {
    advice = t("系統未在時限內回應。請先確認磁碟已停止作業，再檢查連線並重試。",
               "The system timed out. Wait for disk activity to stop, then check the connection and retry.")
  } else if text.contains("failed to mount") || text.contains("could not mount") || text.contains("無法掛載") {
    advice = t("無法掛載磁碟或映像。請確認映像完整，並在「磁碟工具程式」檢查磁碟。",
               "The volume or image could not be mounted. Verify the image and check the disk in Disk Utility.")
  } else if diskCode != nil && (text.contains("error") || text.contains("diskutil")) {
    advice = t("macOS 無法完成磁碟操作。請在「磁碟工具程式」確認磁碟狀態，並從「檔案 › 開啟日誌」查看詳情。",
               "macOS could not complete the disk operation. Check the drive in Disk Utility and see File › Open Log for details.")
  } else {
    return raw
  }
  let number = diskCode ?? code.map { String($0) }
  return advice + (number.map { " (\($0))" } ?? "")
}
