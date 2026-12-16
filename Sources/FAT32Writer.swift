import Foundation
import DiskArbitration
import CryptoKit

// MARK: - DiskTarget

/// A whole disk the FAT32 pipeline writes to: a real USB drive (opened through authopen) or, for tests and
/// "Save Image Only", a raw disk image attached as a virtual disk the user owns.
struct DiskTarget {
  let id: String
  let bytes: UInt64
  let checkSame: () throws -> Void
  /// Gets permission (may show the password dialog) and returns a function that opens the raw device.
  /// The device itself is opened only later: diskutil can't erase a disk someone holds open.
  let authorize: () throws -> (open: () throws -> Int32, release: () -> Void)
}

func helperURL(_ loader: FATBootloader) throws -> URL {
  let h = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/\(loader.helperName)")
  try require(
    FileManager.default.isExecutableFile(atPath: h.path),
    t("App 裡缺少 syslinux-mac，請重新下載完整的 App。", "syslinux-mac is missing from the app. Download the complete app again.")
  )
  return h
}

/// Runs the SYSLINUX helper; for "install" the device descriptor is its standard input.
func runHelper(_ loader: FATBootloader, _ args: [String], stdin fd: Int32? = nil) throws -> Data {
  let helper = try helperURL(loader)
  do {
    return try run(helper.path, args, timeout: 120, inputFD: fd)
  } catch {
    throw Failure(t("執行 SYSLINUX 失敗：", "SYSLINUX failed: ") + error.localizedDescription)
  }
}

// MARK: - TreeEntry

struct TreeEntry { let path: String
  let isDirectory: Bool
  let bytes: UInt64
}

/// Lists the mounted ISO and checks every name and size against FAT32's limits before anything is erased.
func scanTree(_ root: String) throws -> (entries: [TreeEntry], total: UInt64, skipped: [String]) {
  var entries = [TreeEntry]()
  var total: UInt64 = 0
  var skipped = [String]()
  var seen = Set<String>()
  let invalid = CharacterSet(charactersIn: "\\:*?\"<>|")
  for rel in try FileManager.default.subpathsOfDirectory(atPath: root).sorted() {
    var st = stat()
    try require(lstat(root + "/" + rel, &st) == 0, t("無法讀取 ISO 內的檔案：", "Could not read a file in the ISO: ") + rel)
    let name = (rel as NSString).lastPathComponent
    try require(
      name.rangeOfCharacter(from: invalid) == nil,
      t("ISO 裡的檔名含有 FAT32 不允許的字元：", "A file name in the ISO has characters FAT32 doesn't allow: ") + rel
    )
    try require(
      seen.insert(rel.lowercased()).inserted,
      t("ISO 裡有只差大小寫的檔名，FAT32 無法同時存放：", "The ISO has names that differ only in case, which FAT32 can't hold: ") + rel
    )
    switch st.st_mode & S_IFMT {
    case S_IFDIR: entries.append(TreeEntry(path: rel, isDirectory: true, bytes: 0))

    case S_IFREG:
      try require(
        UInt64(st.st_size) < 4 * 1024 * 1024 * 1024,
        t("ISO 裡有超過 4 GB 的檔案，FAT32 放不下：", "The ISO has a file over 4 GB, which FAT32 can't hold: ") + rel
      )
      entries.append(TreeEntry(path: rel, isDirectory: false, bytes: UInt64(st.st_size)))
      total += UInt64(st.st_size)

    default: skipped.append(rel) // symbolic links and special files cannot exist on FAT32
    }
  }
  return (entries, total, skipped)
}

/// Where the ISO keeps isolinux.cfg; SYSLINUX is pointed there the same way Rufus does.
func isolinuxConfig(_ entries: [TreeEntry]) throws -> String {
  let candidates = ["isolinux/isolinux.cfg", "boot/isolinux/isolinux.cfg", "isolinux.cfg"]
  for candidate in candidates {
    if let file = entries.first(where: { !$0.isDirectory && $0.path.lowercased() == candidate }) {
      return file.path
    }
  }
  throw Failure(t("ISO 裡找不到可複製的 isolinux.cfg 檔案。", "No copyable isolinux.cfg file was found in the ISO."))
}

/// Reads common kernel arguments and GRUB search commands. ISOLINUX menu `LABEL` entries are not volume references.
func bootLabels(in config: String) throws -> Set<String> {
  let statements = config.replacingOccurrences(of: "\\\n", with: " ").split(whereSeparator: \.isNewline)
  let valuePattern = #"(?:"([^"]+)"|'([^']+)'|((?:\\ |[^\s"';|&])+))"#
  let arguments = try NSRegularExpression(pattern: #"(?i)\b(?:CDLABEL|LABEL)="# + valuePattern)
  let searchLabel = try NSRegularExpression(pattern: #"(?i)(?:^|\s)(?:--label|-l)\s+(?:(?:--[\w=-]+)\s+)*"# + valuePattern)
  let kernelCommands = ["append", "linux", "linuxefi", "linux16", "kernel", "options"]
  var labels = Set<String>()
  func add(_ raw: Substring?, kernelArgument: Bool) {
    guard let raw, !raw.contains("$") else { return }
    let value = kernelArgument ? raw.prefix { $0 != ":" } : raw
    let decoded = value.replacingOccurrences(of: "\\ ", with: " ").replacingOccurrences(of: "\\x20", with: " ")
    if !decoded.isEmpty {
      labels.insert(decoded)
    }
  }
  for line in statements {
    guard let command = line.split(whereSeparator: \.isWhitespace).first?.lowercased() else { continue }
    let isKernel = kernelCommands.contains(command)
    guard isKernel || command == "search" else { continue }
    let pattern = isKernel ? arguments : searchLabel
    let text = String(line)
    for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      let value = (1...3).compactMap { Range(match.range(at: $0), in: text) }.first.map { text[$0] }
      add(value, kernelArgument: isKernel)
    }
  }
  return labels
}

func bootLabels(inMountedISO root: URL) throws -> Set<String> {
  let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey]
  let manager = FileManager.default
  var labels = Set<String>()
  let roots = ["isolinux", "syslinux", "boot", "EFI", "grub", "grub2"]
  var configs = ["isolinux.cfg", "syslinux.cfg", "grub.cfg"].map { root.appendingPathComponent($0) }
  for directory in roots {
    let url = root.appendingPathComponent(directory)
    guard
      let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink == false, values.isDirectory == true,
      let entries = manager.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
    else { continue }
    for case let entry as URL in entries {
      if entries.level > 6 || (try? entry.resourceValues(forKeys: keys).isSymbolicLink) == true {
        entries.skipDescendants()
        continue
      }
      if entry.pathExtension.lowercased() == "cfg" {
        configs.append(entry)
      }
      if configs.count >= 64 {
        break
      }
    }
    if configs.count >= 64 {
      break
    }
  }
  for config in configs {
    if let text = try readSmallText(config, limit: 256 * 1024) {
      labels.formUnion(try bootLabels(in: text))
    }
  }
  return labels
}

func inspectBootLabels(_ source: URL) throws -> Set<String> {
  let mount = FileManager.default.temporaryDirectory.appendingPathComponent("usb-image-writer-labels-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { _ = rmdir(mount.path) }
  _ = try run("/usr/bin/hdiutil", [
    "attach",
    "-readonly",
    "-nobrowse",
    "-noverify",
    "-noautoopen",
    "-mountpoint",
    mount.path,
    source.path,
  ], timeout: 60)
  defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path], timeout: 60) }
  return try bootLabels(inMountedISO: mount)
}

func copyFile(_ from: String, _ to: String, _ progress: (UInt64) throws -> Void) throws {
  let src = try FileHandle(forReadingFrom: URL(fileURLWithPath: from))
  defer { try? src.close() }
  // Create once and keep the descriptor for writing. Reject FAT name collisions.
  let fd = open(to, O_CREAT | O_EXCL | O_WRONLY, 0o644)
  try require(fd >= 0, t("無法在 USB 上建立檔案：", "Could not create a file on the USB drive: ") + to)
  let dst = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  let chunk = 8 * 1024 * 1024
  var size = 0
  while let b = try src.read(upToCount: chunk), !b.isEmpty {
    try dst.write(contentsOf: b)
    size += b.count
    try progress(UInt64(b.count))
  }
  // Let FAT coalesce small files until sync + checked unmount. Large files still
  // expose delayed write errors here. Every file is compared after remount.
  if size >= chunk { try dst.synchronize() }
  try dst.close()
}

func sameContent(_ a: String, _ b: String, _ progress: (UInt64) throws -> Void) throws -> Bool {
  let x = try FileHandle(forReadingFrom: URL(fileURLWithPath: a))
  let y = try FileHandle(forReadingFrom: URL(fileURLWithPath: b))
  defer { try? x.close()
    try? y.close()
  }
  while true {
    let p = try x.read(upToCount: 8 * 1024 * 1024) ?? Data()
    let q = try y.read(upToCount: 8 * 1024 * 1024) ?? Data()
    if p != q {
      return false
    }
    if p.isEmpty {
      return true
    }
    try progress(UInt64(p.count))
  }
}

/// macOS stores extended attributes (for example com.apple.provenance, which it adds to every new file) as "._name"
/// files on FAT. A Windows-made drive has none, so they are deleted; names that really are in the ISO are kept.
func removeAppleDouble(_ volume: String, keep: Set<String>) throws -> Int {
  var removed = 0
  for rel in appleDoubleFiles(volume) where !keep.contains(rel.lowercased()) {
    try require(unlink(volume + "/" + rel) == 0, t("無法刪除 macOS 的 ._ 檔案：", "Could not delete a macOS ._ file: ") + rel)
    removed += 1
  }
  return removed
}

/// Every "._" file below `root`. FileManager hides these on FAT volumes, so this walks the tree with readdir.
func appleDoubleFiles(_ root: String, _ prefix: String = "") -> [String] {
  guard let dir = opendir(root + "/" + prefix) else { return [] }
  defer { closedir(dir) }
  var found = [String]()
  while let e = readdir(dir) {
    let name = withUnsafeBytes(of: e.pointee.d_name) { String(decoding: $0.prefix(Int(e.pointee.d_namlen)), as: UTF8.self) }
    if name == "." || name == ".." {
      continue
    }
    let rel = prefix.isEmpty ? name : prefix + "/" + name
    if name.hasPrefix("._") {
      found.append(rel)
    } else if Int32(e.pointee.d_type) == DT_DIR {
      found += appleDoubleFiles(root, rel)
    }
  }
  return found
}

/// Mounts the new FAT32 partition at the app's own empty folder (hidden from Finder) instead of /Volumes/<label>.
/// macOS can refuse the /Volumes mount for a label it still remembers from the disc that was on the drive before
/// ("Volume on diskNs1 failed to mount"), while a private mount point works.
func mountPrivately(_ partition: String, at folder: String) throws -> String {
  if let m = try diskInfo(partition)["MountPoint"] as? String, !m.isEmpty {
    if m == folder {
      return m
    }
    _ = try run("/usr/sbin/diskutil", ["unmount", partition], timeout: 60)
  }
  do { _ = try run("/usr/sbin/diskutil", ["mount", "nobrowse", "-mountPoint", folder, partition], timeout: 60) }
  catch {
    throw Failure(t("無法掛載 USB 上的 FAT32 分割區：", "Could not mount the FAT32 partition on the USB drive: ") + error
      .localizedDescription)
  }
  guard let m = try diskInfo(partition)["MountPoint"] as? String, m == folder else { throw Failure(t(
    "無法掛載 USB 上的 FAT32 分割區。",
    "Could not mount the FAT32 partition on the USB drive."
  )) }
  return m
}

struct VerificationMountError: LocalizedError {
  var errorDescription: String? {
    t("已寫入，但無法確認讀回位置，尚未完成驗證。請重新連接磁碟並核對檔案，確認前請勿使用。",
      "Writing finished, but the read-back volume could not be confirmed. Reconnect the drive and verify its files before use.")
  }
}

// macOS may auto-mount the partition under /Volumes after the raw descriptor closes.
// Only the read-back pass may follow this path. Never select a volume by label.
func verificationRoot(_ target: DiskTarget, partition: String, folder: String, uuid: String?,
                      info: (String) throws -> [String: Any] = diskInfo,
                      mount: (String, String) throws -> Void = { partition, folder in
                        _ = try run("/usr/sbin/diskutil", ["mount", "readOnly", "nobrowse", "-mountPoint", folder, partition], timeout: 60)
                      }) throws -> String {
  for attempt in 0..<4 {
    try target.checkSame()
    let current = try info(partition)
    if let path = current["MountPoint"] as? String, !path.isEmpty {
      let actual = try info(path)
      guard actual["DeviceIdentifier"] as? String == partition,
            actual["ParentWholeDisk"] as? String == target.id,
            actual["MountPoint"] as? String == path,
            uuid == nil || actual["VolumeUUID"] as? String == uuid,
            path == folder || (uuid != nil && path.hasPrefix("/Volumes/")) else {
        logLine("read-back identity mismatch for \(partition) at \(path)")
        throw VerificationMountError()
      }
      try target.checkSame()
      logLine("confirmed read-back mount \(partition) at \(path)")
      return path
    }
    if attempt == 0 {
      try target.checkSame()
      do { try mount(partition, folder) }
      catch { logLine("read-back mount: \(error.localizedDescription)") }
    } else if attempt < 3 {
      Thread.sleep(forTimeInterval: 0.5)
    }
  }
  throw VerificationMountError()
}

/// The selected USB drive as a FAT32 target: same identity checks and authopen path as the image write.
func usbTarget(_ target: USB) -> DiskTarget {
  DiskTarget(id: target.id, bytes: target.bytes, checkSame: {
    let c = try usbInfo(target.id)
    try require(
      c.registry == target.registry && c.tree == target.tree && c.bytes == target.bytes,
      t("USB 已被更換，已停止。", "The USB drive changed; stopped.")
    )
  }, authorize: {
    // Reading a mounted volume of the drive makes macOS ask once for "Removable Volumes" access, if it hasn't yet.
    for volume in (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [] {
      let path = "/Volumes/" + volume
      if
        let info = try? diskInfo(path),
        info["ParentWholeDisk"] as? String == target.id
      {
        _ = try? FileManager.default.contentsOfDirectory(atPath: path)
      }
    }
    let raw = "/dev/r\(target.id)"
    let auth = try preauthorize(raw)
    return (open: {
      let fd = try authopen(raw, auth: auth)
      var opened = stat()
      var device = stat()
      guard
        fstat(fd, &opened) == 0, stat(raw, &device) == 0, opened.st_mode & S_IFMT == S_IFCHR,
        opened.st_rdev == device.st_rdev
      else {
        close(fd)
        throw Failure(t("開啟的裝置不是選定的 USB，已停止。", "The opened device is not the selected USB drive; stopped."))
      }
      return fd
    }, release: { AuthorizationFree(auth, []) })
  })
}

/// FAT32 write: MBR + one active partition named after the ISO label, every ISO file copied,
/// syslinux.cfg pointing at the ISO's isolinux.cfg, matching SYSLINUX installed, then every file read back and compared.
func writeFAT32(
  _ iso: URL,
  _ target: DiskTarget,
  eject: Bool,
  operation: WriteJob? = nil,
  _ progress: (Double, String) -> Void
) throws -> String {
  try operation?.checkCancellation()
  let a = try analyze(iso)
  if let problem = a.fat32Error {
    throw Failure(problem)
  }
  guard let loader = a.fatBootloader else { throw Failure(t("找不到相容的 SYSLINUX。", "No compatible SYSLINUX is available.")) }
  let label = a.label
  let sourceStamp = try verifyAdjacentChecksum(iso, job: operation, progress: progress) ?? ImageStamp(iso)
  let job = FileManager.default.temporaryDirectory.appendingPathComponent(
    "usb-image-writer-\(UUID().uuidString)",
    isDirectory: true
  )
  try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: job) }
  let mnt = job.appendingPathComponent("iso").path
  try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: false)

  progress(0, t("讀取 ISO 內容…", "Reading the ISO…"))
  _ = try run(
    "/usr/bin/hdiutil",
    ["attach", "-readonly", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mnt, iso.path],
    timeout: 120
  )
  defer { _ = try? run("/usr/bin/hdiutil", ["detach", mnt, "-force"], timeout: 60) }
  let tree = try scanTree(mnt)
  try operation?.checkCancellation()
  let config = try isolinuxConfig(tree.entries)
  try require(!tree.entries.contains { $0.isDirectory && $0.path.lowercased() == "syslinux.cfg" }, t(
    "ISO 根目錄的 syslinux.cfg 是資料夾，無法安裝開機設定。",
    "The ISO has a directory named syslinux.cfg where the boot configuration must be installed."
  ))
  // What goes on the drive: every ISO file, plus (like Rufus) the EFI folder from the ISO's EFI boot image when the
  // ISO has no EFI folder of its own. Rufus writes those names in upper case, so this does too.
  var copies = tree.entries.map { (src: mnt + "/" + $0.path, dst: $0.path, dir: $0.isDirectory, bytes: $0.bytes) }
  var efiNote = ""
  var efiMount: String?
  defer {
    if let m = efiMount {
      _ = try? run("/usr/bin/hdiutil", ["detach", m, "-force"], timeout: 60)
    }
  }
  if
    !tree.entries.contains(where: { $0.path.lowercased() == "efi" }),
    let image = ["images/efiboot.img", "isolinux/efiboot.img", "boot/grub/efi.img", "EFI/efiboot.img"]
      .first(where: { FileManager.default.fileExists(atPath: mnt + "/" + $0) })
  {
    let efi = job.appendingPathComponent("efi").path
    try FileManager.default.createDirectory(atPath: efi, withIntermediateDirectories: false)
    _ = try run(
      "/usr/bin/hdiutil",
      [
        "attach",
        "-readonly",
        "-nobrowse",
        "-noverify",
        "-noautoopen",
        "-imagekey",
        "diskimage-class=CRawDiskImage",
        "-mountpoint",
        efi,
        mnt + "/" + image,
      ],
      timeout: 60
    )
    efiMount = efi
    if FileManager.default.fileExists(atPath: efi + "/EFI") {
      let extra = try scanTree(efi + "/EFI")
      copies.append((src: efi + "/EFI", dst: "EFI", dir: true, bytes: 0))
      copies += extra.entries.map { (
        src: efi + "/EFI/" + $0.path,
        dst: "EFI/" + $0.path.uppercased(),
        dir: $0.isDirectory,
        bytes: $0.bytes
      ) }
      efiNote = " efi=\(image):\(extra.entries.count)"
    }
  }
  let total = copies.reduce(0) { $0 + $1.bytes }
  let fileCount = copies.filter { !$0.dir }.count
  try require(
    total + 64 * 1024 * 1024 <= target.bytes,
    t("USB 容量不足：需要約 ", "The USB drive is too small: it needs about ") + sizeText(total + 64 * 1024 * 1024) + t("。", ".")
  )
  let ldlinux = try runHelper(loader, ["emit"])
  let mbrCode = try runHelper(loader, ["mbr"])
  let coreModule = try loader.coreModule()
  let rootCore = copies.first { $0.dst.lowercased() == "ldlinux.c32" }
  try require(ldlinux.count > 30_000 && mbrCode.count == 440, t("SYSLINUX 檔案不完整。", "The SYSLINUX files are incomplete."))
  try require(!copies.contains { $0.dst.lowercased() == "ldlinux.sys" }, t(
    "ISO 根目錄已包含 ldlinux.sys，無法保留該檔並安裝 SYSLINUX。",
    "The ISO already has ldlinux.sys at its root, where SYSLINUX must install its boot file."
  ))
  if let coreModule {
    try require(coreModule.starts(with: [0x7f, 0x45, 0x4c, 0x46]), t("SYSLINUX 模組已損壞。", "The SYSLINUX module is damaged."))
    if let rootCore {
      let isMatching = !rootCore.dir && rootCore.bytes == coreModule.count &&
        (try? Data(contentsOf: URL(fileURLWithPath: rootCore.src))) == coreModule
      try require(isMatching, t(
        "ISO 根目錄的 ldlinux.c32 與內建的 SYSLINUX \(loader.rawValue) 不相符。",
        "The ISO's root ldlinux.c32 differs from the bundled SYSLINUX \(loader.rawValue) module."
      ))
    }
  }
  logLine(
    "fat32 start: \(iso.lastPathComponent) label=\(label) \(a.isolinux ?? "") files=\(tree.entries.count) bytes=\(total) config=\(config) skipped=\(tree.skipped.count)\(efiNote) target=\(target.id)"
  )

  // Everything above only read. From here on the drive is changed, so authorize first: cancelling leaves it untouched.
  try operation?.checkCancellation()
  try target.checkSame()
  progress(0, t("等待管理者授權…", "Waiting for administrator authorization…"))
  let authorization = try target.authorize()
  defer { authorization.release() }
  try unmountBeforeWrite(target.id, job: operation, checkSame: target.checkSame, progress: progress)
  try sourceStamp.check(iso)

  progress(0, t("建立 FAT32 分割區…", "Creating the FAT32 partition…"))
  try operation?.beginChangingDisk()
  _ = try run("/usr/sbin/diskutil", ["eraseDisk", "FAT32", label, "MBRFormat", "/dev/\(target.id)"], timeout: 300)
  try target.checkSame()
  let partition = target.id + "s1"
  try operation?.checkCancellation()
  let info = try diskInfo(partition)
  let offset = number(info, "PartitionMapPartitionOffset")
  try require(offset > 0 && offset % 512 == 0, t("無法確認 FAT32 分割區的位置。", "Could not locate the FAT32 partition."))
  // Its own folder, outside the work folder: cleanup unmounts it and removes only the empty folder, never USB files.
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usb-image-writer-volume-\(UUID().uuidString)").path
  try require(mkdir(folder, 0o700) == 0, t("無法建立掛載資料夾。", "Could not create the mount folder."))
  // diskutil reports the resolved path (/private/var/…), so compare against that.
  guard let resolved = realpath(folder, nil) else { rmdir(folder)
    throw Failure(t("無法建立掛載資料夾。", "Could not create the mount folder."))
  }
  let mountFolder = String(cString: resolved)
  free(resolved)
  defer {
    if (try? target.checkSame()) != nil, (try? diskInfo(partition)["MountPoint"] as? String) == mountFolder {
      _ = try? run(
        "/usr/sbin/diskutil",
        ["unmount", "force", partition],
        timeout: 60
      )
    }
    rmdir(mountFolder)
  }
  let volume = try mountPrivately(partition, at: mountFolder)
  let writtenUUID = try diskInfo(partition)["VolumeUUID"] as? String
  logLine("fat32 partition \(partition) offset=\(offset) mounted at \(volume)")
  // Keep Spotlight and fseventsd from adding their folders to the drive.
  FileManager.default.createFile(atPath: volume + "/.metadata_never_index", contents: Data())
  try? FileManager.default.createDirectory(atPath: volume + "/.fseventsd", withIntermediateDirectories: true)
  FileManager.default.createFile(atPath: volume + "/.fseventsd/no_log", contents: Data())

  operation?.stage = .write
  progress(0, t("複製檔案…", "Copying files…"))
  var copied: UInt64 = 0
  var last = -1.0
  var rate = TransferRate()
  func tick(_ n: UInt64, _ base: Double, _ text: String) throws {
    try operation?.checkCancellation()
    copied += n
    let now = ProcessInfo.processInfo.systemUptime
    if now - last > 0.2 || copied == total {
      last = now
      progress(base + 0.5 * Double(copied) / Double(max(total, 1)), text + " " + rate.detail(copied, total))
    }
  }
  for c in copies {
    try operation?.checkCancellation()
    let to = volume + "/" + c.dst
    if c.dir {
      try FileManager.default.createDirectory(atPath: to, withIntermediateDirectories: true)
      continue
    }
    try FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try copyFile(c.src, to) { try tick($0, 0, t("複製檔案…", "Copying files…")) }
  }
  try operation?.checkCancellation()
  if !FileManager.default.fileExists(atPath: volume + "/syslinux.cfg") {
    let dir = "/" + (config as NSString).deletingLastPathComponent
    // Same text and CRLF line endings as the syslinux.cfg Rufus writes.
    let cfg = "DEFAULT loadconfig\r\n\r\nLABEL loadconfig\r\n  CONFIG /\(config)\r\n  APPEND \(dir == "/" ? "/" : dir + "/")\r\n"
    try Data(cfg.utf8).write(to: URL(fileURLWithPath: volume + "/syslinux.cfg"))
  }
  try ldlinux.write(to: URL(fileURLWithPath: volume + "/ldlinux.sys"))
  if let coreModule, rootCore == nil {
    try coreModule.write(to: URL(fileURLWithPath: volume + "/ldlinux.c32"))
  }
  // Hidden + read-only, like Rufus, so nobody deletes or edits the boot loader by accident.
  try require(
    chflags(volume + "/ldlinux.sys", UInt32(UF_HIDDEN | UF_IMMUTABLE)) == 0,
    t("無法設定 ldlinux.sys 屬性。", "Could not set the ldlinux.sys attributes.")
  )
  let isoNames = Set(copies.map { $0.dst.lowercased() })
  let removed = try removeAppleDouble(volume, keep: isoNames)
  logLine("fat32 removed \(removed) AppleDouble files")
  try operation?.checkCancellation()
  try target.checkSame()
  operation?.stage = .sync
  progress(0.5, t("同步 FAT32 檔案…", "Flushing FAT32 files…"))
  sync()
  try operation?.checkCancellation()
  try target.checkSame()
  _ = try run("/usr/sbin/diskutil", ["unmount", partition], timeout: 120)
  operation?.recordWrite(bytes: total, since: rate.started)
  try target.checkSame()
  try operation?.checkCancellation()

  progress(0.5, t("安裝 SYSLINUX 開機程式…", "Installing the SYSLINUX boot loader…"))
  let fd = try authorization.open()
  var closed = false
  defer {
    if !closed {
      close(fd)
    }
  }
  try target.checkSame()
  try operation?.checkCancellation()
  let installed = String(decoding: try runHelper(loader, ["install", String(offset)], stdin: fd), as: UTF8.self)
    .trimmingCharacters(in: .whitespacesAndNewlines)
  logLine("fat32 \(installed)")
  try target.checkSame()
  try operation?.checkCancellation()
  // MBR: SYSLINUX boot code, partition table kept, first partition marked active.
  var mbr = [UInt8](repeating: 0, count: 512)
  try require(pread(fd, &mbr, 512, 0) == 512, t("無法讀取 MBR。", "Could not read the MBR."))
  try require(
    mbr[510] == 0x55 && mbr[511] == 0xaa && [0x0b, 0x0c].contains(mbr[450]),
    t("MBR 不是預期的 FAT32 分割表。", "The MBR is not the expected FAT32 partition table.")
  )
  mbr.replaceSubrange(0..<440, with: mbrCode)
  for i in 0..<4 { mbr[446 + i * 16] = i == 0 ? 0x80 : 0x00 }
  try require(pwrite(fd, mbr, 512, 0) == 512 && fsync(fd) == 0, t("無法寫入 MBR。", "Could not write the MBR."))
  var after = [UInt8](repeating: 0, count: 512)
  try require(pread(fd, &after, 512, 0) == 512 && after == mbr, t("MBR 驗證失敗。", "MBR verification failed."))
  close(fd)
  closed = true
  try operation?.checkCancellation()

  // Read every file back from the drive and compare it with the ISO.
  operation?.stage = .verify
  progress(0.5, t("開始讀回驗證…", "Starting read-back verification…"))
  let check: String
  do {
    check = try verificationRoot(target, partition: partition, folder: mountFolder, uuid: writtenUUID)
  } catch {
    logLine("cannot confirm read-back volume: \(error.localizedDescription)")
    try target.checkSame()
    throw VerificationMountError()
  }
  copied = 0
  rate = TransferRate()
  for c in copies where !c.dir {
    try operation?.checkCancellation()
    try require(
      try sameContent(c.src, check + "/" + c.dst) { try tick($0, 0.5, t("讀回驗證…", "Verifying…")) },
      t("讀回內容不符：", "Read-back mismatch: ") + c.dst
    )
  }
  try require(
    FileManager.default.fileExists(atPath: check + "/ldlinux.sys") && FileManager.default
      .fileExists(atPath: check + "/syslinux.cfg"),
    t("USB 上缺少 SYSLINUX 檔案。", "SYSLINUX files are missing on the USB drive.")
  )
  if let coreModule {
    let path = check + "/" + (rootCore?.dst ?? "ldlinux.c32")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == coreModule, t(
      "SYSLINUX 的 ldlinux.c32 讀回驗證失敗。",
      "SYSLINUX ldlinux.c32 failed read-back verification."
    ))
  }
  let leftovers = appleDoubleFiles(check).filter { !isoNames.contains($0.lowercased()) }
  try require(leftovers.isEmpty, t("USB 上仍有 macOS 的 ._ 檔案：", "macOS ._ files are still on the drive: ") + (leftovers.first ?? ""))
  try sourceStamp.check(iso)
  try target.checkSame()
  try operation?.finishVerification()
  operation?.stage = .eject
  progress(1, eject ? t("退出 USB…", "Ejecting USB…") : t("卸載映像…", "Unmounting image…"))
  logLine("fat32 verified \(fileCount) files, \(total) bytes")
  let didEject: Bool
  if eject {
    didEject = (try? run("/usr/sbin/diskutil", ["eject", "/dev/\(target.id)"], timeout: 120)) != nil
  } else {
    _ = try run("/usr/sbin/diskutil", ["unmountDisk", "/dev/\(target.id)"], timeout: 120)
    didEject = false
  }
  var note = t("完成：已建立 FAT32（", "Done: FAT32 drive \"") + label + t("），複製並逐一讀回驗證 ", "\" created; ") + "\(fileCount)" + t(
    " 個檔案，SYSLINUX \(loader.rawValue) 已安裝。",
    " files copied and verified, SYSLINUX \(loader.rawValue) installed. "
  )
  if !tree.skipped.isEmpty {
    note += t(
      "略過 \(tree.skipped.count) 個 FAT32 不支援的連結。",
      "Skipped \(tree.skipped.count) links FAT32 can't store. "
    )
  }
  if eject {
    note += didEject
      ? t("USB 已退出，可以拔除。", "The USB drive was ejected and can be removed.")
      : t("請先手動退出 USB 再拔除。", "Eject the USB drive before removing it.")
  }
  return note
}

/// "Save Image Only" for FAT32: builds the same layout inside a raw disk image file.
func makeFAT32Image(
  _ iso: URL,
  _ output: URL,
  operation: WriteJob? = nil,
  _ progress: (Double, String) -> Void
) throws -> String {
  try require(
    !FileManager.default.fileExists(atPath: output.path),
    t("輸出檔已存在，請換一個檔名。", "The output file already exists. Choose another name.")
  )
  let a = try analyze(iso)
  if let problem = a.fat32Error {
    throw Failure(problem)
  }
  let size = (a.bytes + a.bytes / 20 + 128 * 1024 * 1024) / (1024 * 1024) * (1024 * 1024)
  try operation?.checkCancellation()
  let fd = open(output.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
  try require(fd >= 0, t("無法建立映像檔。", "Could not create the image file."))
  var ok = false
  defer {
    if !ok {
      try? FileManager.default.removeItem(at: output)
    }
  }
  let resized = ftruncate(fd, off_t(size)) == 0
  close(fd)
  try require(resized, t("無法設定映像檔大小。", "Could not set the image file size."))
  let attached = String(
    decoding: try run(
      "/usr/bin/hdiutil",
      ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-nomount", output.path],
      timeout: 60
    ),
    as: UTF8.self
  )
  guard
    let dev = attached.split(whereSeparator: { $0.isWhitespace }).first.map(String.init),
    dev.hasPrefix("/dev/disk")
  else { throw Failure(t(
    "無法掛上映像檔。",
    "Could not attach the image file."
  )) }
  let id = String(dev.dropFirst(5))
  let attachmentID = try registryID(id)
  let imagePath = output.resolvingSymlinksInPath().standardizedFileURL.path
  func isAttachedImage() throws -> Bool {
    let data = try run("/usr/bin/hdiutil", ["info", "-plist"], timeout: 20)
    let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    return (info?["images"] as? [[String: Any]] ?? []).contains { image in
      guard let path = image["image-path"] as? String, let devices = image["system-entities"] as? [[String: Any]] else {
        return false
      }
      return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == imagePath &&
        devices.contains { $0["dev-entry"] as? String == dev }
    }
  }
  defer {
    if (try? isAttachedImage()) == true {
      _ = try? run("/usr/bin/hdiutil", ["detach", dev, "-force"], timeout: 60)
    }
  }
  let target = DiskTarget(id: id, bytes: size, checkSame: {
    let d = try diskDescription(id)
    try require(
      try registryID(id) == attachmentID &&
        isAttachedImage() &&
        d[kDADiskDescriptionMediaWholeKey as String] as? Bool == true &&
        number(d, kDADiskDescriptionMediaSizeKey as String) == size,
      t("映像裝置已改變。", "The image device changed.")
    )
  }, authorize: {
    (open: {
      let fd = open("/dev/r" + id, O_RDWR)
      try require(fd >= 0, t("無法開啟映像裝置。", "Could not open the image device."))
      return fd
    }, release: { })
  })
  let note = try writeFAT32(iso, target, eject: false, operation: operation, progress)
  ok = true
  return note
}
