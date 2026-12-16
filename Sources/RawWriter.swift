import Foundation
import Security
import CryptoKit

// MARK: - PermissionBlocked

/// macOS privacy protection refused raw access to the drive (EPERM).
struct PermissionBlocked: LocalizedError {
  let detail: String

  var errorDescription: String? {
    t(
      "macOS 的隱私保護擋下了對 USB 的直接存取（",
      "macOS privacy protection blocked direct access to the USB drive ("
    ) + detail + t("）。", ").")
  }
}

/// Opens a device through Apple's /usr/libexec/authopen, which asks for an administrator password in its own
/// macOS dialog and passes the open descriptor back over a socket. The app never runs as root, and macOS
/// privacy rules that block raw removable-disk access for ad-hoc root helpers do not apply.
/// Asks for the administrator password once, up front, for opening `path` read-write. The returned authorization
/// is handed to authopen later (-extauth), so a multi-step write needs only one prompt, and cancelling it
/// happens before anything on the drive is changed.
func preauthorize(_ path: String) throws -> AuthorizationRef {
  var ref: AuthorizationRef?
  try require(
    AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess && ref != nil,
    t("無法建立授權。", "Could not create an authorization.")
  )
  let auth = ref!
  let status: OSStatus = ("sys.openfile.readwrite." + path).withCString { name in
    var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
    return withUnsafeMutablePointer(to: &item) { p in
      var rights = AuthorizationRights(count: 1, items: p)
      return AuthorizationCopyRights(auth, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
    }
  }
  logLine("preauthorize \(path): status=\(status)")
  if status == errAuthorizationSuccess {
    return auth
  }
  AuthorizationFree(auth, [])
  if status == errAuthorizationCanceled {
    throw Cancelled()
  }
  throw Failure(t("授權失敗（\(status)）。", "Authorization failed (\(status))."))
}

func authopen(_ path: String, auth: AuthorizationRef? = nil) throws -> Int32 {
  var sv: [Int32] = [-1, -1]
  try require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0, t("無法建立授權通道。", "Could not create the authorization channel."))
  defer { close(sv[0]) }
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
  p.arguments = ["-stdoutpipe"] + (auth == nil ? [] : ["-extauth"]) + ["-o", String(O_RDWR), path]
  p.standardOutput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: false)
  let errors = Pipe()
  p.standardError = errors
  let input = Pipe()
  if auth != nil {
    p.standardInput = input
  }
  do { try p.run() } catch { close(sv[1])
    throw error
  }
  close(sv[1])
  if let auth {
    var external = AuthorizationExternalForm()
    if AuthorizationMakeExternalForm(auth, &external) == errAuthorizationSuccess {
      input.fileHandleForWriting.write(withUnsafeBytes(of: &external) { Data($0) })
    }
    try? input.fileHandleForWriting.close()
  }
  var fd: Int32 = -1
  var data = [UInt8](repeating: 0, count: 16)
  var control = [UInt8](repeating: 0, count: 64)
  data.withUnsafeMutableBytes { d in control.withUnsafeMutableBytes { c in
    var iov = iovec(iov_base: d.baseAddress, iov_len: d.count)
    withUnsafeMutablePointer(to: &iov) { iovp in
      var msg = msghdr(
        msg_name: nil,
        msg_namelen: 0,
        msg_iov: iovp,
        msg_iovlen: 1,
        msg_control: c.baseAddress,
        msg_controllen: socklen_t(c.count),
        msg_flags: 0
      )
      var r: Int
      repeat { r = recvmsg(sv[0], &msg, 0) } while
        r < 0 && errno == EINTR
      // One SCM_RIGHTS message carrying one descriptor; its data starts after the 4-byte-aligned header.
      if r > 0 && msg.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size + 4) {
        let h = c.load(as: cmsghdr.self)
        if h.cmsg_level == SOL_SOCKET && h.cmsg_type == SCM_RIGHTS {
          fd = c.load(
            fromByteOffset: (MemoryLayout<cmsghdr>.size + 3) & ~3,
            as: Int32.self
          )
        }
      }
    }
  }}
  p.waitUntilExit()
  let message = (String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)
  logLine("authopen \(path): exit=\(p.terminationStatus) fd=\(fd) stderr=\(message.isEmpty ? "-" : message)")
  if fd >= 0 && p.terminationStatus == 0 {
    return fd
  }
  if fd >= 0 {
    close(fd)
  }
  let lower = message.lowercased()
  if lower.contains("not permitted") {
    throw PermissionBlocked(detail: "authopen: " + message)
  }
  if message.isEmpty || lower.contains("cancel") || lower.contains("authoriz") {
    throw Cancelled()
  }
  throw Failure(t("無法開啟 USB：", "Could not open the USB drive: ") + message)
}

func writeAll(_ fd: Int32, _ data: Data) throws {
  try data.withUnsafeBytes { b in
    var at = 0
    while at < b.count {
      let n = Darwin.write(fd, b.baseAddress!.advanced(by: at), b.count - at)
      if n < 0, errno == EINTR {
        continue
      }
      if n < 0, errno == EPERM {
        logLine("write: EPERM")
        throw PermissionBlocked(detail: "write: " + String(cString: strerror(errno)))
      }
      try require(n > 0, t("寫入失敗：", "Write failed: ") + String(cString: strerror(errno)))
      at += n
    }
  }
}

func copyVerify(
  _ source: FileHandle,
  _ fd: Int32,
  _ bytes: UInt64,
  job: WriteJob? = nil,
  _ progress: (Double, String) throws -> Void
) throws -> String {
  var inputHash = SHA256()
  var readHash = SHA256()
  var total: UInt64 = 0
  job?.stage = .write
  var writeRate = TransferRate()
  // Only one source read may be in flight. Join it even on cancellation or write failure
  // before the caller can close the source. All device I/O stays on this thread.
  let block = UInt64(4 * 1024 * 1024)
  var pending: DispatchWorkItem?
  var next: Result<Data, Error>?
  defer { pending?.wait() }
  while total < bytes {
    try job?.checkCancellation()
    let n = Int(min(block, bytes - total))
    let b: Data
    if let read = pending {
      read.wait()
      pending = nil
      guard let result = next else { throw Failure(t("映像讀取失敗。", "Image read failed.")) }
      next = nil
      b = try result.get()
    } else {
      b = try source.read(upToCount: n) ?? Data()
    }
    try require(b.count == n, t("映像檔讀取不完整。", "The image could not be read completely."))
    try job?.checkCancellation()
    let remaining = bytes - total - UInt64(n)
    if remaining > 0 {
      let count = Int(min(block, remaining))
      let read = DispatchWorkItem { next = Result { try source.read(upToCount: count) ?? Data() } }
      pending = read
      DispatchQueue.global(qos: .userInitiated).async(execute: read)
    }
    try writeAll(fd, b)
    inputHash.update(data: b)
    total += UInt64(n)
    try progress(
      0.5 * Double(total) / Double(bytes),
      t("寫入 USB… ", "Writing to USB… ") + writeRate.detail(total, bytes)
    )
  }
  try job?.checkCancellation()
  job?.stage = .sync
  try progress(0.5, t("同步 USB 資料…", "Flushing USB data…"))
  try require(fsync(fd) == 0, t("USB 同步失敗。", "Could not flush the USB drive."))
  job?.recordWrite(bytes: bytes, since: writeRate.started)
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法從 USB 讀回。", "Could not read back from the USB drive."))
  total = 0
  try job?.checkCancellation()
  job?.stage = .verify
  try progress(0.5, t("開始讀回驗證…", "Starting read-back verification…"))
  var readRate = TransferRate()
  var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
  while total < bytes {
    try job?.checkCancellation()
    let count = Int(min(UInt64(buffer.count), bytes - total))
    let n = Darwin.read(fd, &buffer, count)
    if n < 0 && errno == EINTR {
      continue
    }
    try require(n > 0, t("USB 讀回失敗。", "Reading back from the USB drive failed."))
    buffer.withUnsafeBytes { raw in
      readHash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[..<n]))
    }
    total += UInt64(n)
    try progress(
      0.5 + 0.5 * Double(total) / Double(bytes),
      t("讀回驗證… ", "Verifying… ") + readRate.detail(total, bytes)
    )
  }
  let a = hex(inputHash.finalize())
  let b = hex(readHash.finalize())
  try require(a == b, t("USB 讀回的 SHA-256 不符，請不要使用這顆 USB。", "The USB read-back SHA-256 does not match. Do not use this drive."))
  return a
}

/// Only retry normal unmounts. Never replay eraseDisk or force a busy user volume off-line.
func unmountBeforeWrite(
  _ id: String, job: WriteJob?, checkSame: () throws -> Void,
  progress: (Double, String) -> Void,
  wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
  unmount: (String) throws -> Void = { disk in
    _ = try run("/usr/sbin/diskutil", ["unmountDisk", "/dev/" + disk], timeout: 60)
  }
) throws {
  for attempt in 1...3 {
    try job?.checkCancellation()
    try checkSame()
    try job?.checkCancellation()
    progress(0, attempt == 1 ? t("卸載 USB…", "Unmounting USB…") :
      t("USB 使用中，重試卸載（\(attempt)/3）…", "USB busy, retrying unmount (\(attempt)/3)…"))
    do {
      try unmount(id)
    } catch {
      logLine("unmount \(id) attempt \(attempt): \(error.localizedDescription)")
      try job?.checkCancellation()
      guard attempt < 3 else {
        throw Failure(t(
          "無法卸載 USB，尚未開始清除或寫入。請關閉正在使用隨身碟的檔案、Finder 視窗或終端機，再重試。",
          "Could not unmount the USB drive. No erase or write started. Close files, Finder windows or terminals using the drive and retry."
        ) + "\n\n" + error.localizedDescription)
      }
      wait(Double(attempt))
      continue
    }
    try checkSame()
    try job?.checkCancellation()
    return
  }
}

/// Writes a prepared image to the drive, reads it all back, compares SHA-256 and ejects.
/// The drive identity (IOKit registry ID, device path, capacity) is re-checked after every step that waits.
func flashImage(
  _ image: URL,
  _ prepared: Prepared,
  _ target: USB,
  job: WriteJob,
  _ progress: (Double, String) -> Void
) throws -> String {
  func sameDrive() throws -> USB {
    let c = try usbInfo(target.id)
    try require(
      c.registry == target.registry && c.tree == target.tree && c.bytes == target.bytes && c.bytes >= prepared.bytes,
      t("USB 已被更換或容量不足，已停止。", "The USB drive changed or is too small; stopped.")
    )
    return c
  }
  try job.checkCancellation()
  let current = try sameDrive()
  logLine("write start: \(current.label) image=\(prepared.bytes) bytes sha256=\(prepared.sha256)")
  // Reading a mounted volume of the drive makes macOS ask once for "Removable Volumes" access, if it hasn't yet.
  for volume in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] {
    let path = "/Volumes/" + volume
    if
      let info = try? diskInfo(path),
      info["ParentWholeDisk"] as? String == current.id
    {
      _ = try? FileManager.default.contentsOfDirectory(atPath: path)
    }
  }
  try job.checkCancellation()
  progress(0, t("等待管理者授權…", "Waiting for administrator authorization…"))
  let fd = try authopen("/dev/r\(current.id)")
  var closed = false
  defer {
    if !closed {
      if job.needsRewrite {
        _ = fsync(fd)
      }
      close(fd)
    }
  }
  var opened = stat()
  var device = stat()
  try require(
    fstat(fd, &opened) == 0 && stat("/dev/r\(current.id)", &device) == 0 && opened.st_mode & S_IFMT == S_IFCHR && opened
      .st_rdev == device.st_rdev,
    t("開啟的裝置不是選定的 USB，已停止。", "The opened device is not the selected USB drive; stopped.")
  )
  try unmountBeforeWrite(current.id, job: job, checkSame: { _ = try sameDrive() }, progress: progress)
  logLine("unmounted \(current.id); writing")
  // Remove stale backup partition metadata without touching bytes belonging to the image.
  let tail = max(prepared.bytes, current.bytes > 1048576 ? current.bytes - 1048576 : current.bytes)
  if tail < current.bytes {
    try require(
      lseek(fd, off_t(tail), SEEK_SET) == off_t(tail),
      t("無法清除舊分割表尾端。", "Could not clear the old partition table backup.")
    )
    try job.beginChangingDisk()
    try writeAll(fd, Data(repeating: 0, count: Int(current.bytes - tail)))
  }
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法定位 USB 起點。", "Could not seek to the start of the USB drive."))
  let source = try FileHandle(forReadingFrom: image)
  defer { try? source.close() }
  try job.beginChangingDisk()
  job.stage = .write
  progress(0, t("寫入 USB…", "Writing to USB…"))
  let hash = try copyVerify(source, fd, prepared.bytes, job: job) { fraction, message in progress(fraction, message) }
  try require(
    hash == prepared.sha256,
    t("暫存映像在寫入期間被改動，USB 驗證未通過。", "The prepared image changed while writing; USB verification failed.")
  )
  try job.finishVerification()
  job.stage = .eject
  progress(1, t("退出 USB…", "Ejecting USB…"))
  close(fd)
  closed = true
  logLine("verified \(current.id): sha256=\(hash)")
  let eject = (try? sameDrive()) != nil && (try? run("/usr/sbin/diskutil", ["eject", "/dev/\(current.id)"], timeout: 60)) != nil
  return t("完成：已寫入並讀回驗證（SHA-256 相符）。", "Done: written and verified (SHA-256 matches). ") + (eject
    ? t("USB 已退出，可以拔除。", "The USB drive was ejected and can be removed.")
    : t("請先手動退出 USB 再拔除。", "Eject the USB drive before removing it."))
}
