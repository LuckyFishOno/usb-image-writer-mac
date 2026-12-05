import AppKit
import CryptoKit
import Darwin
import DiskArbitration
import IOKit
import Security
import UniformTypeIdentifiers

// MARK: - Lang

enum Lang: String { case zh, en }
var lang: Lang = {
  if let saved = UserDefaults.standard.string(forKey: "language"), let l = Lang(rawValue: saved) {
    return l
  }
  return (Locale.preferredLanguages.first ?? "en").hasPrefix("zh") ? .zh : .en
}()

/// Returns the Traditional Chinese or English text for the current language.
func t(_ zh: String, _ en: String) -> String {
  lang == .zh ? zh : en
}

// MARK: - Failure

struct Failure: LocalizedError {
  init(_ message: String) {
    self.message = message
  }

  let message: String

  var errorDescription: String? {
    message
  }
}

func require(_ test: Bool, _ message: @autoclosure () -> String) throws {
  if !test {
    throw Failure(message())
  }
}

func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
  bytes.map { String(format: "%02x", $0) }.joined()
}

func le(_ d: Data, _ at: Int, _ count: Int = 4) -> UInt64 {
  (0..<count).reduce(UInt64(0)) { $0 | UInt64(d[d.startIndex + at + $1]) << (8 * $1) }
}

func run(_ path: String, _ args: [String], timeout: TimeInterval? = nil) throws -> Data {
  let p = Process()
  let output = Pipe()
  let errors = Pipe()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = args
  p.standardOutput = output
  p.standardError = errors
  let exited = DispatchSemaphore(value: 0)
  p.terminationHandler = { _ in exited.signal() }
  try p.run()
  var data = Data()
  var error = Data()
  let reads = DispatchGroup()
  DispatchQueue.global().async(group: reads) { data = output.fileHandleForReading.readDataToEndOfFile() }
  DispatchQueue.global().async(group: reads) { error = errors.fileHandleForReading.readDataToEndOfFile() }
  if let timeout, exited.wait(timeout: .now() + timeout) == .timedOut {
    p.terminate()
    if exited.wait(timeout: .now() + 2) == .timedOut {
      kill(p.processIdentifier, SIGKILL)
    }
    throw Failure(t("等候逾時：", "Timed out: ") + ([(path as NSString).lastPathComponent] + args).joined(separator: " "))
  }
  if timeout == nil {
    exited.wait()
  }
  reads.wait()
  let text = (String(data: error, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  try require(p.terminationStatus == 0, text.isEmpty ? t("執行失敗：", "Command failed: ") + path : text)
  return data
}

func diskInfo(_ name: String) throws -> [String: Any] {
  // diskutil can stall on a drive it cannot probe; never let one drive block the app.
  let d = try run("/usr/sbin/diskutil", ["info", "-plist", name], timeout: 20)
  return try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] ?? [:]
}

func number(_ d: [String: Any], _ name: String) -> UInt64 {
  (d[name] as? NSNumber)?.uint64Value ?? 0
}

func sizeText(_ n: UInt64) -> String {
  ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .decimal)
}

// MARK: - USB

struct USB: Codable {
  let id: String
  let name: String
  let tree: String
  let bytes: UInt64
  let registry: UInt64
  var volumes = [String]()

  var label: String {
    "\(name)  ·  \(sizeText(bytes))  ·  \(id)" + (volumes.isEmpty
      ? ""
      : "  ·  " + volumes.joined(separator: ", "))
  }

  /// Big drives are more likely an external disk with data than a USB stick.
  var large: Bool {
    bytes > 256_000_000_000
  }
}

func volumeDisks(_ mount: String) throws -> Set<String> {
  let info = try diskInfo(mount)
  var result = Set<String>()
  if let parent = info["ParentWholeDisk"] as? String {
    result.insert(parent)
  }
  if let container = info["APFSContainerReference"] as? String {
    let d = try run("/usr/sbin/diskutil", ["apfs", "list", "-plist"], timeout: 20)
    let all = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] ?? [:]
    for item in all["Containers"] as? [[String: Any]] ?? [] where item["ContainerReference"] as? String == container {
      for store in item["PhysicalStores"] as? [[String: Any]] ?? [] {
        if let id = store["DeviceIdentifier"] as? String {
          let storeInfo = try diskInfo(id)
          if let parent = storeInfo["ParentWholeDisk"] as? String {
            result.insert(parent)
          }
        }
      }
    }
  }
  // On an external startup system, fail closed if its physical store could not be resolved.
  if mount == "/" && info["Internal"] as? Bool == false {
    try require(
      result.contains(where: { $0.range(of: "^disk[0-9]+$", options: .regularExpression) != nil }),
      t("無法確認目前的系統磁碟，已停止列出寫入目標。", "Could not identify the current startup disk, so no targets are listed.")
    )
  }
  return result
}

func startupDisks() throws -> Set<String> {
  try volumeDisks("/")
}

func registryID(_ id: String) throws -> UInt64 {
  let service = id.withCString { IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, $0)) }
  try require(service != 0, t("無法確認 USB 的 IOKit 識別。", "Could not find the USB drive in IOKit."))
  defer { IOObjectRelease(service) }
  var result: UInt64 = 0
  try require(
    IORegistryEntryGetRegistryEntryID(service, &result) == KERN_SUCCESS,
    t("無法讀取 USB 識別。", "Could not read the USB drive's identity.")
  )
  return result
}

let daSession = DASessionCreate(kCFAllocatorDefault)
/// Disk facts from DiskArbitration. Unlike `diskutil info`, it answers at once even for drives macOS is still probing.
func diskDescription(_ id: String) throws -> [String: Any] {
  guard
    let session = daSession, let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id),
    let d = DADiskCopyDescription(disk) as? [String: Any]
  else { throw Failure(t("找不到這個磁碟：", "Disk not found: ") + id) }
  return d
}

func usbInfo(_ id: String) throws -> USB {
  try require(
    id.range(of: "^disk[0-9]+$", options: .regularExpression) != nil,
    t("只接受完整的外接 USB 磁碟。", "Only whole external USB disks are accepted.")
  )
  let d = try diskDescription(id)
  try require(
    d[kDADiskDescriptionMediaWholeKey as String] as? Bool == true,
    t("目標必須是完整磁碟，不能是分割區。", "The target must be a whole disk, not a partition.")
  )
  try require(
    d[kDADiskDescriptionDeviceInternalKey as String] as? Bool == false &&
      d[kDADiskDescriptionDeviceProtocolKey as String] as? String == "USB",
    t("只允許外接 USB，內建磁碟一律拒絕。", "Only external USB drives are allowed; internal disks are refused.")
  )
  try require(
    d[kDADiskDescriptionMediaWritableKey as String] as? Bool == true,
    t("目標必須是可寫入的實體 USB。", "The target must be a writable physical USB drive.")
  )
  try require(
    number(d, kDADiskDescriptionMediaBlockSizeKey as String) == 512,
    t("目前只支援 512-byte 邏輯磁區的 USB。", "Only USB drives with 512-byte logical sectors are supported.")
  )
  try require(!(try startupDisks()).contains(id), t("禁止覆寫目前的系統磁碟。", "The current startup disk can never be overwritten."))
  let tree = d[kDADiskDescriptionMediaPathKey as String] as? String ?? ""
  try require(!tree.isEmpty, t("無法確認 USB 的裝置位置。", "Could not determine the USB drive's device path."))
  // Media size is the physical capacity, not the size of a filesystem written by dd/Etcher.
  let physical = number(d, kDADiskDescriptionMediaSizeKey as String)
  try require(physical > 0, t("無法取得 USB 實體容量。", "Could not read the USB drive's physical capacity."))
  let name = (d[kDADiskDescriptionMediaNameKey as String] as? String ?? "USB").replacingOccurrences(of: " Media", with: "")
  return USB(id: id, name: name, tree: tree, bytes: physical, registry: try registryID(id))
}

func listUSBs() throws -> [USB] {
  let d = try run("/usr/sbin/diskutil", ["list", "-plist", "external", "physical"], timeout: 20)
  let all = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] ?? [:]
  var names = [String: [String]]()
  for disk in all["AllDisksAndPartitions"] as? [[String: Any]] ?? [] {
    guard let id = disk["DeviceIdentifier"] as? String else { continue }
    names[id] = ((disk["Partitions"] as? [[String: Any]] ?? []) + [disk]).compactMap { $0["VolumeName"] as? String }
      .filter { !$0.isEmpty }
  }
  return (all["WholeDisks"] as? [String] ?? []).compactMap { id in
    guard var usb = try? usbInfo(id) else { return nil }
    usb.volumes = names[id] ?? []
    return usb
  }
}

func validateTarget(_ source: URL, _ selected: USB) throws {
  guard let mount = try source.resourceValues(forKeys: [.volumeURLKey]).volume else { throw Failure(t(
    "無法確認映像檔所在的磁碟。",
    "Could not determine which disk holds the image."
  )) }
  try require(
    !(try volumeDisks(mount.path)).contains(selected.id),
    t("映像檔就放在要清除的 USB 上，請先把它複製到 Mac。", "The image is stored on the USB drive that would be erased. Copy it to your Mac first.")
  )
  let current = try usbInfo(selected.id)
  try require(
    current.registry == selected.registry && current.tree == selected.tree && current.bytes == selected.bytes,
    t("USB 已被更換，請重新選擇。", "The USB drive changed. Please select it again.")
  )
}

// MARK: - WriteMode

enum WriteMode: String, Codable, CaseIterable {
  case exact
  case fat32
  case hybrid

  // MARK: Internal

  var title: String {
    switch self {
    case .exact: return t("完整複製映像", "Write image as-is")
    case .fat32: return t("FAT32（和 Rufus 相同）", "FAT32 (like Rufus)")
    case .hybrid: return t("補上 USB 開機區（保持 ISO 原樣）", "Add USB boot sector (ISO kept as-is)")
    }
  }

  var detail: String {
    switch self {
    case .exact:
      return t(
        "逐位元寫入映像內容，和 dd／Etcher 相同（長度不是 512 的倍數時尾端補零）。能否開機取決於映像本身。",
        "Copies the image byte for byte, like dd or Etcher (zero-padded to a 512-byte boundary). Whether it boots depends on the image itself."
      )

    case .fat32:
      return t(
        "建立 FAT32 分割區，複製 ISO 裡的所有檔案，再安裝 SYSLINUX 4.07 開機程式。USB 可讀寫、Finder 看得到檔案。給 ISOLINUX 4.x 以下的 Linux ISO，Legacy BIOS 開機。USB 名稱會設成 ISO 的卷標，請不要改名。",
        "Creates a FAT32 partition, copies every file from the ISO and installs the SYSLINUX 4.07 boot loader. The drive is writable and its files show in Finder. For Linux ISOs with ISOLINUX 4.x or older; Legacy BIOS boot. The drive is named after the ISO's label — don't rename it."
      )

    case .hybrid:
      return t(
        "給以 ISOLINUX 開機的 Linux ISO：只在開頭加上 Legacy BIOS 的 USB 開機區，其餘內容逐位元不變。Finder 中會顯示為唯讀光碟。不支援 Windows ISO、UEFI。",
        "For Linux ISOs that boot with ISOLINUX: only adds a Legacy BIOS USB boot sector at the start; everything else stays byte for byte. Finder shows it as a read-only disc. Not for Windows ISOs or UEFI."
      )
    }
  }
}

// MARK: - Level

enum Level { case ok, warn, info, bad }

// MARK: - ISO

struct ISO { let source: URL
  let bytes: UInt64
  let label: String
  let hybrid: Bool
}

// MARK: - Analysis

/// What the app can tell about an image before writing it, used to recommend a mode.
struct Analysis {
  let url: URL
  let bytes: UInt64
  let isISO: Bool
  let label: String
  let hasBootSector: Bool
  let hasGPT: Bool
  let hasElTorito: Bool
  let hybridError: String?
  var isolinux: String? = nil
  var fat32Error: String? = nil

  var hybridOK: Bool {
    hybridError == nil
  }

  var fat32OK: Bool {
    fat32Error == nil
  }

  var usbReady: Bool {
    hasBootSector || hasGPT
  }

  var recommended: WriteMode {
    usbReady || !isISO ? .exact : fat32OK ? .fat32 : hybridOK ? .hybrid : .exact
  }

  var kind: String {
    isISO ? (label.isEmpty ? "ISO 9660" : "ISO 9660 · \(label)") : t("磁碟映像", "Disk image")
  }

  /// The individual checks behind the hint, shown under "How was this detected?".
  var evidence: [(Bool, String)] {
    [
      (
        hasBootSector,
        hasBootSector
          ? t("有 MBR 開機簽章（第 510–511 byte 為 55 AA）", "MBR boot signature present (bytes 510–511 are 55 AA)")
          : t("沒有 MBR 開機簽章（第 510–511 byte 不是 55 AA）", "No MBR boot signature (bytes 510–511 are not 55 AA)")
      ),
      (
        hasGPT,
        hasGPT
          ? t("有 GPT 分割表（第 512 byte 起為 \"EFI PART\"）", "GPT header present (\"EFI PART\" at byte 512)")
          : t("沒有 GPT 分割表（第 512 byte 起不是 \"EFI PART\"）", "No GPT header (no \"EFI PART\" at byte 512)")
      ),
      (
        isISO,
        isISO
          ? t("是 ISO 9660 光碟映像（第 16 磁區有 CD001）", "ISO 9660 disc image (CD001 in sector 16)")
          : t("不是 ISO 9660 光碟映像", "Not an ISO 9660 disc image")
      ),
      (
        hasElTorito,
        hasElTorito
          ? t("有光碟開機記錄 El Torito（第 17 磁區）", "CD boot record present (El Torito, sector 17)")
          : t("沒有光碟開機記錄 El Torito", "No CD boot record (El Torito)")
      ),
      (
        fat32OK,
        fat32OK
          ? t("可做 FAT32：", "FAT32 possible: ") + (isolinux ?? "") + t("，卷標 ", ", label ") + label + t(
            " 可直接當 USB 名稱",
            " fits as the drive name"
          )
          : t("不能做 FAT32：", "FAT32 not possible: ") + (fat32Error ?? "")
      ),
      (
        hybridOK,
        hybridOK
          ? t(
            "可補 USB 開機區：x86 BIOS 入口 + ISOLINUX hybrid 簽章",
            "Can add USB boot sector: x86 BIOS entry + ISOLINUX hybrid signature"
          )
          : t("不能補 USB 開機區：", "Can't add USB boot sector: ") + (hybridError ?? "")
      ),
    ]
  }

  var reasoning: String {
    usbReady
      ? t(
        "USB 開機時，BIOS／UEFI 會讀第一個磁區的 MBR 或 GPT。這個映像已經有，所以原樣寫入即可。",
        "When booting from USB, BIOS/UEFI reads the MBR or GPT at the start of the drive. This image already has one, so it can be written as-is."
      )
      : t(
        "USB 被當成硬碟開機時，BIOS 只執行第一個磁區（MBR）的開機碼。這個映像開頭沒有 MBR／GPT，光碟用的 El Torito 記錄在 USB 上不會被讀取，所以原樣寫入通常開不到選單。",
        "When a USB drive boots as a hard disk, the BIOS only runs the boot code in the first sector (the MBR). This image has no MBR/GPT there, and the CD-only El Torito record is not read from USB, so written as-is it usually won't reach its menu."
      )
  }

  var hint: (Level, String) {
    if usbReady {
      return (
        .ok,
        t("已含 USB 開機結構（MBR／GPT），直接完整複製即可。", "Already has a USB boot structure (MBR/GPT). Writing it as-is is all it needs.")
      )
    }
    if isISO, hasElTorito, fat32OK || hybridOK {
      let m = recommended.title
      return (.warn, t(
        "這個 ISO 只有光碟用的開機資料，原樣寫入 USB 通常開不到選單。建議使用「\(m)」。",
        "This ISO only has CD boot data, so written as-is it usually won't reach its menu from USB. \"\(m)\" is recommended."
      ))
    }
    if isISO, hasElTorito {
      return (.warn, t(
        "這個 ISO 只有光碟用的開機資料，而且不是本工具能轉換的 ISOLINUX 格式（例如 Windows 安裝 ISO）。原樣寫入後可能無法從 USB 開機。",
        "This ISO only has CD boot data and isn't an ISOLINUX ISO this tool can convert (a Windows installer, for example). Written as-is, it may not boot from USB."
      ))
    }
    if isISO {
      return (.info, t("這個 ISO 沒有開機資料，寫入後可當資料碟使用。", "This ISO has no boot data; the USB will work as a data disk."))
    }
    return (.info, t("不是 ISO，將逐位元原樣寫入。", "Not an ISO; it will be written byte for byte."))
  }

  func available(_ m: WriteMode) -> Bool {
    m == .exact || (m == .fat32 ? fat32OK : hybridOK)
  }

  func unavailableReason(_ m: WriteMode) -> String? {
    m == .fat32 ? fat32Error : m == .hybrid ? hybridError : nil
  }
}

func analyze(_ url: URL) throws -> Analysis {
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  try require(values.isRegularFile == true, t("請選擇映像檔，不能是資料夾或裝置。", "Choose an image file, not a folder or device."))
  let bytes = UInt64(values.fileSize ?? 0)
  try require(bytes > 0, t("映像檔是空的。", "The image file is empty."))
  let f = try FileHandle(forReadingFrom: url)
  defer { try? f.close() }
  let head = try f.read(upToCount: 1024) ?? Data()
  var isISO = false
  var label = ""
  var elTorito = false
  if bytes >= 18 * 2048 {
    try f.seek(toOffset: 16 * 2048)
    let pvd = try f.read(upToCount: 2048) ?? Data()
    let record = try f.read(upToCount: 2048) ?? Data()
    if pvd.count == 2048 && pvd[0] == 1 && String(data: pvd[1..<6], encoding: .ascii) == "CD001" {
      isISO = true
      label = String(data: pvd[40..<72], encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      elTorito = record.count == 2048 && record[0] == 0 && String(data: record[
        7..<30
      ], encoding: .ascii) == "EL TORITO SPECIFICATION"
    }
  }
  let boot = head.count >= 512 && head[510] == 0x55 && head[511] == 0xaa
  let gpt = head.count >= 520 && String(data: head[512..<520], encoding: .ascii) == "EFI PART"
  var hybridError: String?
  if !isISO {
    hybridError = t("不是 ISO 9660 映像。", "Not an ISO 9660 image.")
  } else {
    do { _ = try inspectISO(url) } catch { hybridError = error.localizedDescription }
  }
  var a = Analysis(
    url: url,
    bytes: bytes,
    isISO: isISO,
    label: label,
    hasBootSector: boot,
    hasGPT: gpt,
    hasElTorito: elTorito,
    hybridError: hybridError
  )
  a.isolinux = elTorito ? isolinuxVersion(url) : nil
  a.fat32Error = fat32Problem(a)
  return a
}

/// "ISOLINUX 4.05" from the El Torito boot image, if the ISO boots with ISOLINUX.
func isolinuxVersion(_ url: URL) -> String? {
  guard let f = try? FileHandle(forReadingFrom: url) else { return nil }
  defer { try? f.close() }
  guard
    (try? f.seek(toOffset: 17 * 2048)) != nil, let record = try? f.read(upToCount: 2048),
    record.count == 2048
  else { return nil }
  guard
    (try? f.seek(toOffset: le(record, 71) * 2048)) != nil, let c = try? f.read(upToCount: 2048),
    c.count == 2048
  else { return nil }
  guard (try? f.seek(toOffset: le(c, 40) * 2048)) != nil, let loader = try? f.read(upToCount: 64 * 1024) else { return nil }
  guard let r = loader.range(of: Data("ISOLINUX ".utf8)) else { return nil }
  let tail = loader[r.upperBound..<min(r.upperBound + 12, loader.endIndex)]
  let version = String(decoding: tail, as: UTF8.self).prefix { $0.isNumber || $0 == "." }
  return version.isEmpty ? nil : "ISOLINUX " + version
}

/// Characters a FAT volume label may hold (upper case only, so LABEL= in boot configs still matches).
let fatLabelCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 !#$%&'()-@^_`{}~")
func fat32Problem(_ a: Analysis) -> String? {
  guard a.isISO, a.hasElTorito else { return t("不是可開機的 ISO。", "Not a bootable ISO.") }
  guard let v = a.isolinux else { return t(
    "這個 ISO 不是用 ISOLINUX 開機（例如 Windows 或 GRUB 的 ISO）。",
    "This ISO doesn't boot with ISOLINUX (for example a Windows or GRUB ISO)."
  ) }
  let major = Int(v.dropFirst("ISOLINUX ".count).prefix { $0.isNumber }) ?? 0
  guard major >= 3, major <= 4 else { return v + t(
    " 需要相同版本的 SYSLINUX，目前只內建 4.07（支援 3.x、4.x）。",
    " needs a matching SYSLINUX; only 4.07 is bundled (for 3.x and 4.x)."
  ) }
  guard !a.label.isEmpty, a.label.count <= 11, a.label.allSatisfy({ fatLabelCharacters.contains($0) }) else {
    return t(
      "ISO 卷標「\(a.label)」不能原樣當 FAT32 名稱（最多 11 個大寫字元），開機設定裡的 LABEL= 會對不上。",
      "The ISO label \"\(a.label)\" can't be used as a FAT32 name as-is (max 11 upper-case characters), so LABEL= in the boot config wouldn't match."
    )
  }
  return nil
}

func inspectImage(_ url: URL, _ mode: WriteMode) throws -> ISO {
  if mode == .hybrid {
    return try inspectISO(url)
  }
  precondition(mode == .exact, "FAT32 mode does not prepare an image file")
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  try require(
    values.isRegularFile == true && (values.fileSize ?? 0) > 0,
    t("請選擇非空白的一般映像檔。", "Choose a non-empty regular image file.")
  )
  return ISO(source: url, bytes: UInt64(values.fileSize!), label: "", hybrid: false)
}

func inspectISO(_ url: URL) throws -> ISO {
  let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
  try require(values.isRegularFile == true, t("請選擇 ISO 映像檔，不能是裝置或資料夾。", "Choose an ISO file, not a device or folder."))
  let bytes = UInt64(values.fileSize ?? 0)
  try require(
    bytes > 40 * 2048 && bytes < 2_000_000_000_000,
    t("ISO 大小超出 MBR 轉換範圍。", "The ISO size is outside the range an MBR can describe.")
  )
  let f = try FileHandle(forReadingFrom: url)
  defer { try? f.close() }
  let area = try f.read(upToCount: 32768) ?? Data()
  try f.seek(toOffset: 16 * 2048)
  let pvd = try f.read(upToCount: 2048) ?? Data()
  try require(
    pvd.count == 2048 && pvd[0] == 1 && String(data: pvd[1..<6], encoding: .ascii) == "CD001",
    t("不是 ISO 9660 映像。", "Not an ISO 9660 image.")
  )
  let label = String(data: pvd[40..<72], encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let record = try f.read(upToCount: 2048) ?? Data()
  try require(
    record.count == 2048 && record[0] == 0 && String(data: record[7..<30], encoding: .ascii) == "EL TORITO SPECIFICATION",
    t("沒有光碟開機記錄（El Torito）。", "No CD boot record (El Torito).")
  )
  let catalog = le(record, 71) * 2048
  try require(catalog + 2048 <= bytes, t("開機目錄超出檔案範圍。", "The boot catalog lies outside the file."))
  try f.seek(toOffset: catalog)
  let c = try f.read(upToCount: 2048) ?? Data()
  try require(c.count == 2048, t("開機目錄不完整。", "The boot catalog is incomplete."))
  let sum = stride(from: 0, to: 32, by: 2).reduce(UInt64(0)) { $0 + le(c, $1, 2) }
  try require(
    c[0] == 1 && c[1] == 0 && c[30] == 0x55 && c[31] == 0xaa && sum & 65535 == 0,
    t("第一個開機入口不是 x86 BIOS（可能是 UEFI 專用 ISO）。", "The first boot entry is not x86 BIOS (the ISO may be UEFI-only).")
  )
  try require(
    c[32] == 0x88 && c[33] == 0 && le(c, 38, 2) == 4 && [0, 0x7c0].contains(le(c, 34, 2)),
    t("開機入口不是 ISOLINUX 格式。", "The boot entry is not in ISOLINUX format.")
  )
  let bootLBA = le(c, 40)
  try require(bootLBA * 2048 + 68 <= bytes, t("開機載入器超出檔案範圍。", "The boot loader lies outside the file."))
  try f.seek(toOffset: bootLBA * 2048 + 64)
  try require(
    try f.read(upToCount: 4) == Data([0xfb, 0xc0, 0x78, 0x70]),
    t("開機載入器不是支援 hybrid 的 ISOLINUX。", "The boot loader is not an ISOLINUX build with hybrid support.")
  )
  let hybrid = area.count == 32768 && area[510] == 0x55 && area[511] == 0xaa && area[446] == 0x80 && area[450] == 0x17 && le(
    area,
    454
  ) == 0 && le(area, 432) == bootLBA * 4
  try require(
    hybrid || !area.contains(where: { $0 != 0 }),
    t("映像開頭已有未知的資料，為避免覆蓋已停止。", "The start of the image already holds unknown data; stopped to avoid overwriting it.")
  )
  return ISO(source: url, bytes: bytes, label: label, hybrid: hybrid)
}

func perlURL() throws -> URL {
  let q = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/isohybrid.pl")
  try require(
    FileManager.default.fileExists(atPath: q.path),
    t("App 裡缺少 isohybrid.pl，請重新下載完整的 App。", "isohybrid.pl is missing from the app. Download the complete app again.")
  )
  return q
}

/// Deterministic MBR disk ID, so the same ISO always yields a byte-identical USB image.
func mbrID(_ url: URL, bytes: UInt64) throws -> UInt32 {
  let f = try FileHandle(forReadingFrom: url)
  defer { try? f.close() }
  try f.seek(toOffset: 16 * 2048)
  var h = SHA256()
  h.update(data: try f.read(upToCount: 2048) ?? Data())
  h.update(data: Data(String(bytes).utf8))
  let d = Array(h.finalize())
  let v = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
  return v == 0 ? 1 : v
}

// MARK: - Prepared

struct Prepared: Codable { let bytes: UInt64
  let sha256: String
  let sourceSHA256: String
}

func prepare(_ source: URL, _ output: URL, mode: WriteMode, progress: (Double, String) -> Void) throws -> Prepared {
  let iso = try inspectImage(source, mode)
  try require(
    !FileManager.default.fileExists(atPath: output.path),
    t("輸出檔已存在，請換一個檔名。", "The output file already exists. Choose another name.")
  )
  try require(
    output.isFileURL && !output.path.hasPrefix("/dev/"),
    t("輸出必須是一般檔案，不能是裝置。", "The output must be a regular file, not a device.")
  )
  let available = try output.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
    .volumeAvailableCapacity ?? 0
  try require(
    UInt64(max(0, available)) > iso.bytes + 16 * 1024 * 1024,
    t("Mac 的可用空間不足，至少需要和映像一樣大的空間。", "Not enough free space on your Mac; at least the size of the image is needed.")
  )
  progress(0.02, t("複製映像…", "Copying image…"))
  let cloned = source.path.withCString { s in output.path.withCString { d in clonefile(s, d, 0) } } == 0
  if !cloned {
    let src = try FileHandle(forReadingFrom: source)
    defer { try? src.close() }
    let fd = open(output.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    try require(fd >= 0, t("無法建立輸出檔。", "Could not create the output file."))
    let dst = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var total: UInt64 = 0
    while let b = try src.read(upToCount: 8 * 1024 * 1024), !b.isEmpty {
      try dst.write(contentsOf: b)
      total += UInt64(b.count)
      progress(0.02 + 0.18 * Double(total) / Double(iso.bytes), t("複製映像…", "Copying image…"))
    }
    try dst.close()
  }
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
  do {
    progress(0.22, mode == .hybrid ? t("加上 USB 開機區…", "Adding the USB boot sector…") : t("準備映像…", "Preparing image…"))
    if mode == .hybrid && !iso.hybrid {
      let id = try mbrID(source, bytes: iso.bytes)
      _ = try run("/usr/bin/perl", [(try perlURL()).path, "-h", "255", "-s", "63", "-id", String(id), output.path])
    }
    if mode == .exact && iso.bytes % 512 != 0 {
      let tail = try FileHandle(forWritingTo: output)
      try tail.seekToEnd()
      try tail.write(contentsOf: Data(repeating: 0, count: Int(512 - iso.bytes % 512)))
      try tail.close()
    }
    let made = try inspectImage(output, mode)
    try require(mode == .exact || made.hybrid, t("開機區驗證失敗。", "Boot sector verification failed."))
    let src = try FileHandle(forReadingFrom: source)
    let dst = try FileHandle(forReadingFrom: output)
    defer { try? src.close()
      try? dst.close()
    }
    var sh = SHA256()
    var dh = SHA256()
    let start: UInt64 = mode == .hybrid ? 512 : 0
    if start > 0 {
      sh.update(data: try src.read(upToCount: Int(start)) ?? Data())
      dh.update(data: try dst.read(upToCount: Int(start)) ?? Data())
    }
    var position = start
    while position < iso.bytes {
      let n = Int(min(UInt64(8 * 1024 * 1024), iso.bytes - position))
      let a = try src.read(upToCount: n) ?? Data()
      let b = try dst.read(upToCount: n) ?? Data()
      try require(a.count == n && a == b, t("處理過程改動了映像的資料區，已停止。", "Processing changed the image's data area; stopped."))
      sh.update(data: a)
      dh.update(data: b)
      position += UInt64(n)
      progress(0.25 + 0.7 * Double(position) / Double(iso.bytes), t("逐位元核對映像…", "Checking image byte for byte…"))
    }
    while let b = try dst.read(upToCount: 8 * 1024 * 1024), !b.isEmpty {
      try require(!b.contains(where: { $0 != 0 }), t("映像尾端的填補不是零。", "The image's tail padding is not zero."))
      dh.update(data: b)
    }
    try require(
      try inspectImage(source, mode).bytes == iso.bytes,
      t("來源檔案在處理期間被改動。", "The source file changed during processing.")
    )
    let result = Prepared(bytes: made.bytes, sha256: hex(dh.finalize()), sourceSHA256: hex(sh.finalize()))
    progress(1, t("映像已準備好，內容核對通過。", "Image prepared and checked."))
    return result
  } catch { try? FileManager.default.removeItem(at: output)
    throw error
  }
}

// MARK: - Comparison

struct Comparison { let length: UInt64
  let sizeA: UInt64
  let sizeB: UInt64
  let shaA: String
  let shaB: String
  let differing: UInt64
  let ranges: [(UInt64, UInt64)]
}

/// Opens a regular file, or an external USB disk read-only.
func openReadOnly(_ path: String) throws -> (Int32, UInt64, String) {
  let name = (path as NSString).lastPathComponent.replacingOccurrences(of: "rdisk", with: "disk")
  if name.range(of: "^disk[0-9]+$", options: .regularExpression) != nil, path.hasPrefix("/dev/") || !path.contains("/") {
    let usb = try usbInfo(name)
    let fd = open("/dev/r\(name)", O_RDONLY)
    try require(
      fd >= 0,
      errno == EACCES
        ? t("讀取 USB 需要管理者權限，請在指令前加上 sudo。", "Reading a USB drive needs administrator rights; run the command with sudo.")
        : t("無法開啟 USB：", "Could not open the USB drive: ") + String(cString: strerror(errno))
    )
    return (fd, usb.bytes, usb.label)
  }
  let fd = open(path, O_RDONLY | O_NOFOLLOW)
  try require(fd >= 0, t("無法開啟：", "Could not open: ") + path)
  var st = stat()
  fstat(fd, &st)
  guard st.st_mode & S_IFMT == S_IFREG else { close(fd)
    throw Failure(t("只能比對一般檔案或外接 USB：", "Only regular files or external USB drives can be compared: ") + path)
  }
  return (fd, UInt64(st.st_size), path)
}

/// Compares the first `length` bytes (the first file's size) and lists differing byte ranges.
func compare(_ a: String, _ b: String) throws -> Comparison {
  let (fa, sa, _) = try openReadOnly(a)
  defer { close(fa) }
  let (fb, sb, _) = try openReadOnly(b)
  defer { close(fb) }
  let length = min(sa, sb)
  let chunk = 4 * 1024 * 1024
  var ba = [UInt8](repeating: 0, count: chunk)
  var bb = [UInt8](repeating: 0, count: chunk)
  var ha = SHA256()
  var hb = SHA256()
  var position: UInt64 = 0
  var differing: UInt64 = 0
  var ranges = [(UInt64, UInt64)]()
  func fill(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) throws {
    // Raw devices need 512-byte multiples; the extra bytes are ignored.
    let want = (count + 511) / 512 * 512
    var got = 0
    while got < count {
      let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: got), want - got) }
      if n < 0 && errno == EINTR {
        continue
      }
      try require(n > 0, t("讀取失敗。", "Read failed."))
      got += n
    }
  }
  while position < length {
    let n = Int(min(UInt64(chunk), length - position))
    try fill(fa, &ba, n)
    try fill(fb, &bb, n)
    ha.update(data: Data(ba[0..<n]))
    hb.update(data: Data(bb[0..<n]))
    if ba[0..<n] != bb[0..<n] {
      for i in 0..<n where ba[i] != bb[i] {
        let at = position + UInt64(i)
        differing += 1
        if let last = ranges.last, last.0 + last.1 == at {
          ranges[ranges.count - 1].1 += 1
        } else {
          ranges.append((at, 1))
        }
      }
    }
    position += UInt64(n)
  }
  return Comparison(
    length: length,
    sizeA: sa,
    sizeB: sb,
    shaA: hex(ha.finalize()),
    shaB: hex(hb.finalize()),
    differing: differing,
    ranges: ranges
  )
}

func compareCommand(_ a: String, _ b: String) throws -> Int32 {
  let r = try compare(a, b)
  print("A: \(a)  (\(r.sizeA) bytes)")
  print("B: \(b)  (\(r.sizeB) bytes)")
  print("Compared: first \(r.length) bytes")
  print("SHA-256 A: \(r.shaA)")
  print("SHA-256 B: \(r.shaB)")
  if r.sizeA > r.sizeB {
    print("NOTE: B is shorter than A; the last \(r.sizeA - r.sizeB) bytes of A were not compared.")
  }
  if r.differing == 0 {
    print("RESULT: IDENTICAL")
    return 0
  }
  print("RESULT: DIFFERENT — \(r.differing) bytes in \(r.ranges.count) range(s)")
  for (at, n) in r.ranges.prefix(50) { print(String(format: "  0x%010llx – 0x%010llx  (%llu bytes)", at, at + n - 1, n)) }
  if r.ranges.count > 50 {
    print("  … \(r.ranges.count - 50) more range(s)")
  }
  return 2
}

// MARK: - Cancelled

struct Cancelled: Error { }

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

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/USB Image Writer.log")
/// Appends one line to ~/Library/Logs/USB Image Writer.log (steps and errors only, never file contents).
func logLine(_ text: String) {
  let line = "\(ISO8601DateFormatter().string(from: Date()))  \(text)\n"
  if let h = try? FileHandle(forWritingTo: logURL) {
    h.seekToEndOfFile()
    h.write(Data(line.utf8))
    try? h.close()
  } else {
    try? Data(line.utf8).write(to: logURL)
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
  _ progress: (Double, String) throws -> Void
) throws -> String {
  var inputHash = SHA256()
  var readHash = SHA256()
  var total: UInt64 = 0
  while total < bytes {
    let n = Int(min(UInt64(4 * 1024 * 1024), bytes - total))
    let b = try source.read(upToCount: n) ?? Data()
    try require(b.count == n, t("映像檔讀取不完整。", "The image could not be read completely."))
    try writeAll(fd, b)
    inputHash.update(data: b)
    total += UInt64(n)
    try progress(
      0.5 * Double(total) / Double(bytes),
      t("寫入 USB… ", "Writing to USB… ") + "\(sizeText(total)) / \(sizeText(bytes))"
    )
  }
  try require(fsync(fd) == 0, t("USB 同步失敗。", "Could not flush the USB drive."))
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法從 USB 讀回。", "Could not read back from the USB drive."))
  total = 0
  var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
  while total < bytes {
    let count = Int(min(UInt64(buffer.count), bytes - total))
    let n = Darwin.read(fd, &buffer, count)
    if n < 0 && errno == EINTR {
      continue
    }
    try require(n > 0, t("USB 讀回失敗。", "Reading back from the USB drive failed."))
    readHash.update(data: Data(buffer[0..<n]))
    total += UInt64(n)
    try progress(
      0.5 + 0.5 * Double(total) / Double(bytes),
      t("讀回驗證… ", "Verifying… ") + "\(sizeText(total)) / \(sizeText(bytes))"
    )
  }
  let a = hex(inputHash.finalize())
  let b = hex(readHash.finalize())
  try require(a == b, t("USB 讀回的 SHA-256 不符，請不要使用這顆 USB。", "The USB read-back SHA-256 does not match. Do not use this drive."))
  return a
}

/// Writes a prepared image to the drive, reads it all back, compares SHA-256 and ejects.
/// The drive identity (IOKit registry ID, device path, capacity) is re-checked after every step that waits.
func flashImage(_ image: URL, _ prepared: Prepared, _ target: USB, _ progress: (Double, String) -> Void) throws -> String {
  func sameDrive() throws -> USB {
    let c = try usbInfo(target.id)
    try require(
      c.registry == target.registry && c.tree == target.tree && c.bytes == target.bytes && c.bytes >= prepared.bytes,
      t("USB 已被更換或容量不足，已停止。", "The USB drive changed or is too small; stopped.")
    )
    return c
  }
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
  progress(0, t("等待管理者授權…", "Waiting for administrator authorization…"))
  let fd = try authopen("/dev/r\(current.id)")
  var closed = false
  defer {
    if !closed {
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
  _ = try sameDrive() // nothing may change while the password dialog was open
  progress(0, t("卸載 USB…", "Unmounting USB…"))
  _ = try run("/usr/sbin/diskutil", ["unmountDisk", "/dev/\(current.id)"], timeout: 60)
  _ = try sameDrive()
  logLine("unmounted \(current.id); writing")
  // Remove stale backup partition metadata without touching bytes belonging to the image.
  let tail = max(prepared.bytes, current.bytes > 1048576 ? current.bytes - 1048576 : current.bytes)
  if tail < current.bytes {
    try require(
      lseek(fd, off_t(tail), SEEK_SET) == off_t(tail),
      t("無法清除舊分割表尾端。", "Could not clear the old partition table backup.")
    )
    try writeAll(fd, Data(repeating: 0, count: Int(current.bytes - tail)))
  }
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法定位 USB 起點。", "Could not seek to the start of the USB drive."))
  let source = try FileHandle(forReadingFrom: image)
  defer { try? source.close() }
  let hash = try copyVerify(source, fd, prepared.bytes) { fraction, message in progress(fraction, message) }
  try require(
    hash == prepared.sha256,
    t("暫存映像在寫入期間被改動，USB 驗證未通過。", "The prepared image changed while writing; USB verification failed.")
  )
  close(fd)
  closed = true
  logLine("verified \(current.id): sha256=\(hash)")
  let eject = (try? run("/usr/sbin/diskutil", ["eject", "/dev/\(current.id)"], timeout: 60)) != nil
  return t("完成：已寫入並讀回驗證（SHA-256 相符）。", "Done: written and verified (SHA-256 matches). ") + (eject
    ? t("USB 已退出，可以拔除。", "The USB drive was ejected and can be removed.")
    : t("請先手動退出 USB 再拔除。", "Eject the USB drive before removing it."))
}

// MARK: - DiskTarget

/// A whole disk the FAT32 pipeline writes to: a real USB drive (opened through authopen) or, for tests and
/// "Save Image Only", a raw disk image attached as a virtual disk the user owns.
struct DiskTarget {
  let id: String
  let bytes: UInt64
  let checkSame: () throws -> Void
  /// Gets permission (may show the password dialog) and returns a function that opens the raw device.
  /// The device itself is opened only later: diskutil can't erase a disk someone holds open.
  let authorize: () throws -> () throws -> Int32
}

func helperURL() throws -> URL {
  let h = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/syslinux-mac")
  try require(
    FileManager.default.isExecutableFile(atPath: h.path),
    t("App 裡缺少 syslinux-mac，請重新下載完整的 App。", "syslinux-mac is missing from the app. Download the complete app again.")
  )
  return h
}

/// Runs the SYSLINUX helper; for "install" the device descriptor is its standard input.
func runHelper(_ args: [String], stdin fd: Int32? = nil) throws -> Data {
  let p = Process()
  let out = Pipe()
  let err = Pipe()
  p.executableURL = try helperURL()
  p.arguments = args
  if let fd {
    p.standardInput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  }
  p.standardOutput = out
  p.standardError = err
  try p.run()
  var data = Data()
  var errors = Data()
  let g = DispatchGroup()
  DispatchQueue.global().async(group: g) { data = out.fileHandleForReading.readDataToEndOfFile() }
  DispatchQueue.global().async(group: g) { errors = err.fileHandleForReading.readDataToEndOfFile() }
  p.waitUntilExit()
  g.wait()
  let message = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  try require(p.terminationStatus == 0, t("安裝 SYSLINUX 失敗：", "Installing SYSLINUX failed: ") + message)
  return data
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
func isolinuxConfig(_ root: String) -> String? {
  ["isolinux/isolinux.cfg", "boot/isolinux/isolinux.cfg", "isolinux.cfg"]
    .first { FileManager.default.fileExists(atPath: root + "/" + $0) }
}

func copyFile(_ from: String, _ to: String, _ progress: (UInt64) -> Void) throws {
  let src = try FileHandle(forReadingFrom: URL(fileURLWithPath: from))
  defer { try? src.close() }
  try require(
    FileManager.default.createFile(atPath: to, contents: nil),
    t("無法在 USB 上建立檔案：", "Could not create a file on the USB drive: ") + to
  )
  let dst = try FileHandle(forWritingTo: URL(fileURLWithPath: to))
  defer { try? dst.close() }
  while let b = try src.read(upToCount: 8 * 1024 * 1024), !b.isEmpty { try dst.write(contentsOf: b)
    progress(UInt64(b.count))
  }
  try dst.synchronize()
}

func sameContent(_ a: String, _ b: String, _ progress: (UInt64) -> Void) throws -> Bool {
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
    progress(UInt64(p.count))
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
    return {
      defer { AuthorizationFree(auth, []) }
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
    }
  })
}

/// Rufus-style write: MBR + one active FAT32 partition named after the ISO label, every ISO file copied,
/// syslinux.cfg pointing at the ISO's isolinux.cfg, SYSLINUX 4.07 installed, then every file read back and compared.
func writeFAT32(_ iso: URL, _ target: DiskTarget, eject: Bool, _ progress: (Double, String) -> Void) throws -> String {
  let a = try analyze(iso)
  if let problem = a.fat32Error {
    throw Failure(problem)
  }
  let label = a.label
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
  guard let config = isolinuxConfig(mnt) else { throw Failure(t(
    "ISO 裡找不到 isolinux.cfg。",
    "isolinux.cfg was not found in the ISO."
  )) }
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
  let ldlinux = try runHelper(["emit"])
  let mbrCode = try runHelper(["mbr"])
  try require(ldlinux.count > 30_000 && mbrCode.count == 440, t("SYSLINUX 檔案不完整。", "The SYSLINUX files are incomplete."))
  logLine(
    "fat32 start: \(iso.lastPathComponent) label=\(label) \(a.isolinux ?? "") files=\(tree.entries.count) bytes=\(total) config=\(config) skipped=\(tree.skipped.count)\(efiNote) target=\(target.id)"
  )

  // Everything above only read. From here on the drive is changed, so authorize first: cancelling leaves it untouched.
  try target.checkSame()
  progress(0, t("等待管理者授權…", "Waiting for administrator authorization…"))
  let openRaw = try target.authorize()
  try target.checkSame()

  progress(0, t("建立 FAT32 分割區…", "Creating the FAT32 partition…"))
  _ = try run("/usr/sbin/diskutil", ["eraseDisk", "FAT32", label, "MBRFormat", "/dev/\(target.id)"], timeout: 300)
  try target.checkSame()
  let partition = target.id + "s1"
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
    if (try? diskInfo(partition)["MountPoint"] as? String) == mountFolder {
      _ = try? run(
        "/usr/sbin/diskutil",
        ["unmount", "force", partition],
        timeout: 60
      )
    }
    rmdir(mountFolder)
  }
  let volume = try mountPrivately(partition, at: mountFolder)
  logLine("fat32 partition \(partition) offset=\(offset) mounted at \(volume)")
  // Keep Spotlight and fseventsd from adding their folders to the drive.
  FileManager.default.createFile(atPath: volume + "/.metadata_never_index", contents: Data())
  try? FileManager.default.createDirectory(atPath: volume + "/.fseventsd", withIntermediateDirectories: true)
  FileManager.default.createFile(atPath: volume + "/.fseventsd/no_log", contents: Data())

  var copied: UInt64 = 0
  var last = Date.distantPast
  func tick(_ n: UInt64, _ base: Double, _ text: String) {
    copied += n
    if Date().timeIntervalSince(last) > 0.2 {
      last = Date()
      progress(base + 0.5 * Double(copied) / Double(max(total, 1)), text + " \(sizeText(copied)) / \(sizeText(total))")
    }
  }
  for c in copies {
    let to = volume + "/" + c.dst
    if c.dir {
      try FileManager.default.createDirectory(atPath: to, withIntermediateDirectories: true)
      continue
    }
    try FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try copyFile(c.src, to) { tick($0, 0, t("複製檔案…", "Copying files…")) }
  }
  if !FileManager.default.fileExists(atPath: volume + "/syslinux.cfg") {
    let dir = "/" + (config as NSString).deletingLastPathComponent
    // Same text and CRLF line endings as the syslinux.cfg Rufus writes.
    let cfg = "DEFAULT loadconfig\r\n\r\nLABEL loadconfig\r\n  CONFIG /\(config)\r\n  APPEND \(dir == "/" ? "/" : dir + "/")\r\n"
    try Data(cfg.utf8).write(to: URL(fileURLWithPath: volume + "/syslinux.cfg"))
  }
  try ldlinux.write(to: URL(fileURLWithPath: volume + "/ldlinux.sys"))
  // Hidden + read-only, like Rufus, so nobody deletes or edits the boot loader by accident.
  try require(
    chflags(volume + "/ldlinux.sys", UInt32(UF_HIDDEN | UF_IMMUTABLE)) == 0,
    t("無法設定 ldlinux.sys 屬性。", "Could not set the ldlinux.sys attributes.")
  )
  let isoNames = Set(copies.map { $0.dst.lowercased() })
  let removed = try removeAppleDouble(volume, keep: isoNames)
  logLine("fat32 removed \(removed) AppleDouble files")
  sync()
  _ = try run("/usr/sbin/diskutil", ["unmount", partition], timeout: 120)
  try target.checkSame()

  progress(0.5, t("安裝 SYSLINUX 開機程式…", "Installing the SYSLINUX boot loader…"))
  let fd = try openRaw()
  var closed = false
  defer {
    if !closed {
      close(fd)
    }
  }
  try target.checkSame()
  let installed = String(decoding: try runHelper(["install", String(offset)], stdin: fd), as: UTF8.self)
    .trimmingCharacters(in: .whitespacesAndNewlines)
  logLine("fat32 \(installed)")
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

  // Read every file back from the drive and compare it with the ISO.
  let check = try mountPrivately(partition, at: mountFolder)
  copied = 0
  for c in copies where !c.dir {
    try require(
      try sameContent(c.src, check + "/" + c.dst) { tick($0, 0.5, t("讀回驗證…", "Verifying…")) },
      t("讀回內容不符：", "Read-back mismatch: ") + c.dst
    )
  }
  try require(
    FileManager.default.fileExists(atPath: check + "/ldlinux.sys") && FileManager.default
      .fileExists(atPath: check + "/syslinux.cfg"),
    t("USB 上缺少 SYSLINUX 檔案。", "SYSLINUX files are missing on the USB drive.")
  )
  let leftovers = appleDoubleFiles(check).filter { !isoNames.contains($0.lowercased()) }
  try require(leftovers.isEmpty, t("USB 上仍有 macOS 的 ._ 檔案：", "macOS ._ files are still on the drive: ") + (leftovers.first ?? ""))
  logLine("fat32 verified \(fileCount) files, \(total) bytes")
  _ = try run("/usr/sbin/diskutil", [eject ? "eject" : "unmountDisk", "/dev/\(target.id)"], timeout: 120)
  var note = t("完成：已建立 FAT32（", "Done: FAT32 drive \"") + label + t("），複製並逐一讀回驗證 ", "\" created; ") + "\(fileCount)" + t(
    " 個檔案，SYSLINUX 4.07 已安裝。",
    " files copied and verified, SYSLINUX 4.07 installed. "
  )
  if !tree.skipped.isEmpty {
    note += t(
      "略過 \(tree.skipped.count) 個 FAT32 不支援的連結。",
      "Skipped \(tree.skipped.count) links FAT32 can't store. "
    )
  }
  if eject {
    note += t("USB 已退出，可以拔除。", "The USB drive was ejected and can be removed.")
  }
  return note
}

/// "Save Image Only" for FAT32: builds the same layout inside a raw disk image file.
func makeFAT32Image(_ iso: URL, _ output: URL, _ progress: (Double, String) -> Void) throws -> String {
  try require(
    !FileManager.default.fileExists(atPath: output.path),
    t("輸出檔已存在，請換一個檔名。", "The output file already exists. Choose another name.")
  )
  let a = try analyze(iso)
  if let problem = a.fat32Error {
    throw Failure(problem)
  }
  let size = (a.bytes + a.bytes / 20 + 128 * 1024 * 1024) / (1024 * 1024) * (1024 * 1024)
  let fd = open(output.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
  try require(fd >= 0 && ftruncate(fd, off_t(size)) == 0, t("無法建立映像檔。", "Could not create the image file."))
  close(fd)
  var ok = false
  defer {
    if !ok {
      try? FileManager.default.removeItem(at: output)
    }
  }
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
  defer { _ = try? run("/usr/bin/hdiutil", ["detach", dev, "-force"], timeout: 60) }
  let target = DiskTarget(id: id, bytes: size, checkSame: {
    let d = try diskDescription(id)
    try require(
      number(d, kDADiskDescriptionMediaSizeKey as String) == size && d[kDADiskDescriptionMediaWholeKey as String] as? Bool ==
        true,
      t("映像裝置已改變。", "The image device changed.")
    )
  }, authorize: {
    {
      let fd = open("/dev/r" + id, O_RDWR)
      try require(fd >= 0, t("無法開啟映像裝置。", "Could not open the image device."))
      return fd
    }
  })
  let note = try writeFAT32(iso, target, eject: false, progress)
  ok = true
  return note
}

// MARK: - UI building blocks

let pageColor = NSColor(calibratedRed: 0.961, green: 0.961, blue: 0.969, alpha: 1)
let lineColor = NSColor(calibratedWhite: 0.87, alpha: 1)

// MARK: - PageView

final class PageView: NSView {

  // MARK: Lifecycle

  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  var onDrop: ((URL) -> Void)?
  var canDrop: () -> Bool = { true }

  override func draw(_ r: NSRect) {
    pageColor.setFill()
    r.fill()
  }

  func url(_ info: NSDraggingInfo) -> URL? {
    info.draggingPasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    )?.first as? URL
  }

  override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
    canDrop() && url(info) != nil ? .copy : []
  }

  override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
    guard canDrop(), let u = url(info) else { return false }
    onDrop?(u)
    return true
  }

}

// MARK: - CardView

final class CardView: NSView {
  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
    NSColor.white.setFill()
    p.fill()
    lineColor.setStroke()
    p.stroke()
  }
}

// MARK: - DropZone

final class DropZone: NSView {
  var onClick: (() -> Void)?

  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
    NSColor(calibratedWhite: 0.985, alpha: 1).setFill()
    p.fill()
    p.setLineDash([5, 4], count: 2, phase: 0)
    p.lineWidth = 1.2
    NSColor(calibratedWhite: 0.78, alpha: 1).setStroke()
    p.stroke()
  }

  override func mouseDown(with _: NSEvent) {
    onClick?()
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

// MARK: - Pill

final class Pill: NSView {

  // MARK: Lifecycle

  init(_ s: String) {
    text = NSAttributedString(
      string: s,
      attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.controlAccentColor]
    )
    super.init(frame: .zero)
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  let text: NSAttributedString

  override var intrinsicContentSize: NSSize {
    NSSize(width: ceil(text.size().width) + 14, height: 18)
  }

  override func draw(_: NSRect) {
    NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    text.draw(at: NSPoint(x: 7, y: (bounds.height - text.size().height) / 2))
  }

}

// MARK: - StepBadge

final class StepBadge: NSView {

  // MARK: Lifecycle

  init(_ number: Int, done: Bool) {
    self.number = number
    self.done = done
    super.init(frame: .zero)
  }

  required init?(coder _: NSCoder) {
    fatalError()
  }

  // MARK: Internal

  let number: Int
  let done: Bool

  override var intrinsicContentSize: NSSize {
    NSSize(width: 20, height: 20)
  }

  override func draw(_: NSRect) {
    let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
    if done {
      NSColor.controlAccentColor.setFill()
      circle.fill()
    } else {
      NSColor(calibratedWhite: 0.6, alpha: 1).setStroke()
      circle.lineWidth = 1.2
      circle.stroke()
    }
    let s = NSAttributedString(
      string: done ? "✓" : "\(number)",
      attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .bold),
        .foregroundColor: done
          ? NSColor.white
          : NSColor(calibratedWhite: 0.4, alpha: 1),
      ]
    )
    s.draw(at: NSPoint(x: (bounds.width - s.size().width) / 2, y: (bounds.height - s.size().height) / 2))
  }

}

// MARK: - OptionRow

final class OptionRow: NSView {
  var selected = false
  var enabled = true
  var onClick: (() -> Void)?

  override func draw(_: NSRect) {
    let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
    if selected {
      NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
      p.fill()
    }
    (selected ? NSColor.controlAccentColor : lineColor).setStroke()
    p.lineWidth = selected ? 1.5 : 1
    p.stroke()
    let c = NSRect(x: 14, y: bounds.height - 30, width: 16, height: 16)
    let ring = NSBezierPath(ovalIn: c)
    if selected {
      NSColor.controlAccentColor.setFill()
      ring.fill()
      NSColor.white.setFill()
      NSBezierPath(ovalIn: c.insetBy(dx: 5, dy: 5)).fill()
    } else {
      NSColor.white.setFill()
      ring.fill()
      NSColor(calibratedWhite: 0.7, alpha: 1).setStroke()
      ring.lineWidth = 1
      ring.stroke()
    }
  }

  override func mouseDown(with _: NSEvent) {
    if enabled {
      onClick?()
    }
  }

  override func resetCursorRects() {
    if enabled {
      addCursorRect(bounds, cursor: .pointingHand)
    }
  }

  override func isAccessibilityElement() -> Bool {
    true
  }

  override func accessibilityRole() -> NSAccessibility.Role? {
    .radioButton
  }

  override func accessibilityValue() -> Any? {
    selected
  }

  override func accessibilityPerformPress() -> Bool {
    if enabled {
      onClick?()
    }
    return enabled
  }
}

func label(_ s: String, _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor) -> NSTextField {
  let f = NSTextField(labelWithString: s)
  f.font = .systemFont(ofSize: size, weight: weight)
  f.textColor = color
  return f
}

func wrapping(_ s: String, _ width: CGFloat, _ size: CGFloat = 12, _ color: NSColor = .secondaryLabelColor) -> NSTextField {
  let f = NSTextField(wrappingLabelWithString: s)
  f.font = .systemFont(ofSize: size)
  f.textColor = color
  f.preferredMaxLayoutWidth = width
  f.translatesAutoresizingMaskIntoConstraints = false
  f.widthAnchor.constraint(equalToConstant: width).isActive = true
  return f
}

func symbol(_ name: String, _ color: NSColor, _ size: CGFloat = 14) -> NSImageView {
  let v = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(
    pointSize: size,
    weight: .medium
  )) ?? NSImage())
  v.contentTintColor = color
  v.setContentHuggingPriority(.required, for: .horizontal)
  return v
}

func levelSymbol(_ level: Level?) -> (String, NSColor) {
  switch level {
  case .ok: return ("checkmark.circle.fill", .systemGreen)
  case .warn: return ("exclamationmark.triangle.fill", .systemOrange)
  case .bad: return ("xmark.octagon.fill", .systemRed)
  case .info: return ("info.circle.fill", .systemBlue)
  case nil: return ("arrow.right.circle", .secondaryLabelColor)
  }
}

func vstack(_ views: [NSView], _ spacing: CGFloat, _ alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
  let s = NSStackView(views: views)
  s.orientation = .vertical
  s.spacing = spacing
  s.alignment = alignment
  return s
}

func hstack(_ views: [NSView], _ spacing: CGFloat, _ alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
  let s = NSStackView(views: views)
  s.orientation = .horizontal
  s.spacing = spacing
  s.alignment = alignment
  return s
}

func pin(_ child: NSView, in parent: NSView, _ inset: NSEdgeInsets) {
  child.translatesAutoresizingMaskIntoConstraints = false
  parent.addSubview(child)
  NSLayoutConstraint.activate([
    child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset.left),
    child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset.right),
    child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset.top),
    child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset.bottom),
  ])
}

func spacer() -> NSView {
  let v = NSView()
  v.setContentHuggingPriority(.defaultLow, for: .horizontal)
  return v
}

// MARK: - App

let pageWidth: CGFloat = 580
let cardInner: CGFloat = 580 - 36

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
  var window: NSWindow!
  let page = PageView()
  var analysis: Analysis?
  var mode = WriteMode.exact
  var usbs = [USB]()
  var selected: UInt64?
  var usbError: String?
  var loadingUSBs = true
  var busy = false
  var fraction = 0.0
  var progressText = ""
  var result: (Level, String)?
  var popup: NSPopUpButton!
  var progress: NSProgressIndicator!
  var statusIcon: NSImageView!
  var statusLabel: NSTextField!
  var writeButton: NSButton!
  var saveButton: NSButton!
  var lockable = [NSControl]()
  var options = [OptionRow]()
  var refreshWork: DispatchWorkItem?
  var session: DASession?
  var showWhy = false
  var previewMode = false
  var previewState = "ready"
  var previewOut = ""

  var selectedUSB: USB? {
    usbs.first { $0.registry == selected }
  }

  var modeAvailable: Bool {
    analysis?.available(mode) ?? (mode == .exact)
  }

  /// Upper bound of the prepared size; isohybrid pads to a 255×63 cylinder.
  var neededBytes: UInt64 {
    guard let a = analysis else { return 0 }
    return a.bytes + (mode == .hybrid ? 255 * 63 * 512 : mode == .fat32 ? 64 * 1024 * 1024 : 512)
  }

  var capacityOK: Bool {
    guard let u = selectedUSB else { return true }
    return u.bytes >= neededBytes
  }

  func applicationDidFinishLaunching(_: Notification) {
    NSApp.appearance = NSAppearance(named: .aqua)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: pageWidth + 56, height: 600),
      styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.title = "USB Image Writer"
    window.isMovableByWindowBackground = true
    window.delegate = self
    window.backgroundColor = pageColor
    window.contentView = page
    page.onDrop = { [weak self] in self?.choose($0) }
    page.canDrop = { [weak self] in !(self?.busy ?? true) }
    buildMenu()
    if !previewMode {
      watchDisks()
      refreshUSB()
    }
    render()
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if previewMode {
      preview(previewState, previewOut)
    }
  }

  func buildMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(
      withTitle: t("關於 USB Image Writer", "About USB Image Writer"),
      action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    appMenu.addItem(
      withTitle: t("隱藏 USB Image Writer", "Hide USB Image Writer"),
      action: #selector(NSApplication.hide(_:)),
      keyEquivalent: "h"
    )
    appMenu.addItem(
      withTitle: t("結束 USB Image Writer", "Quit USB Image Writer"),
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    )
    appItem.submenu = appMenu
    main.addItem(appItem)
    let fileItem = NSMenuItem()
    let fileMenu = NSMenu(title: t("檔案", "File"))
    fileMenu.addItem(withTitle: t("選擇映像檔…", "Choose Image…"), action: #selector(openPanel), keyEquivalent: "o").target = self
    fileMenu.addItem(withTitle: t("只另存處理後映像…", "Save Prepared Image Only…"), action: #selector(saveImage), keyEquivalent: "s")
      .target = self
    fileMenu.addItem(withTitle: t("重新整理 USB", "Refresh USB Drives"), action: #selector(refreshUSB), keyEquivalent: "r")
      .target = self
    fileMenu.addItem(.separator())
    fileMenu.addItem(withTitle: t("關閉視窗", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    fileItem.submenu = fileMenu
    main.addItem(fileItem)
    NSApp.mainMenu = main
  }

  func render() {
    for subview in page.subviews { subview.removeFromSuperview() }
    lockable = []
    options = []

    // Header
    let title = label("USB Image Writer", 22, .bold)
    let subtitle = wrapping(
      t(
        "把映像檔寫入 USB；相容的 Linux ISO 也能補上 USB 開機結構。",
        "Write disk images to USB, and add a USB boot structure to compatible Linux ISOs."
      ),
      pageWidth - 170
    )
    let langControl = NSSegmentedControl(
      labels: ["中文", "English"],
      trackingMode: .selectOne,
      target: self,
      action: #selector(languageChanged(_:))
    )
    langControl.selectedSegment = lang == .zh ? 0 : 1
    langControl.controlSize = .small
    lockable.append(langControl)
    let header = hstack([vstack([title, subtitle], 4), spacer(), langControl], 12, .top)

    let stack = vstack([header, imageCard(), modeCard(), usbCard(), footer()], 14)
    for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalToConstant: pageWidth).isActive = true }
    stack.setCustomSpacing(20, after: header)
    pin(stack, in: page, NSEdgeInsets(top: 40, left: 28, bottom: 24, right: 28))
    updateControls()

    // Resize the window to fit while keeping its top edge in place.
    page.layoutSubtreeIfNeeded()
    let size = page.fittingSize
    let old = window.frame
    var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
    frame.origin = NSPoint(x: old.minX, y: old.maxY - frame.height)
    window.setFrame(frame, display: true, animate: false)
  }

  func card(_ step: Int, _ title: String, done: Bool, _ body: [NSView]) -> NSView {
    let head = hstack([StepBadge(step, done: done), label(title, 14, .semibold)], 8)
    let content = vstack([head] + body, 12)
    let c = CardView()
    pin(content, in: c, NSEdgeInsets(top: 16, left: 18, bottom: 18, right: 18))
    return c
  }

  func imageCard() -> NSView {
    let chooseButton = NSButton(
      title: analysis == nil ? t("選擇檔案…", "Choose File…") : t("更換…", "Change…"),
      target: self,
      action: #selector(openPanel)
    )
    chooseButton.bezelStyle = .rounded
    lockable.append(chooseButton)
    guard let a = analysis else {
      let zone = DropZone()
      zone.onClick = { [weak self] in self?.openPanel() }
      let inner = vstack([
        symbol("arrow.down.doc", .secondaryLabelColor, 26),
        label(t("把映像檔拖到這裡", "Drop an image file here"), 13, .medium),
        label("ISO · IMG · BIN · RAW", 11, .regular, .tertiaryLabelColor),
        chooseButton,
      ], 6, .centerX)
      inner.setCustomSpacing(10, after: inner.arrangedSubviews[2])
      pin(inner, in: zone, NSEdgeInsets(top: 18, left: 12, bottom: 18, right: 12))
      zone.widthAnchor.constraint(equalToConstant: cardInner).isActive = true
      return card(1, t("選擇映像檔", "Choose an image"), done: false, [zone])
    }
    let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: a.url.path))
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.widthAnchor.constraint(equalToConstant: 36).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 36).isActive = true
    let name = label(a.url.lastPathComponent, 13, .medium)
    name.lineBreakMode = .byTruncatingMiddle
    name.toolTip = a.url.path
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let info = label("\(sizeText(a.bytes))  ·  \(a.kind)", 11, .regular, .secondaryLabelColor)
    info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let fileRow = hstack([icon, vstack([name, info], 2), spacer(), chooseButton], 10)
    fileRow.widthAnchor.constraint(equalToConstant: cardInner).isActive = true
    let (level, text) = a.hint, (sym, color) = levelSymbol(level)
    let why = NSButton(
      title: showWhy ? t("隱藏判斷依據", "Hide details") : t("怎麼判斷的？", "How was this detected?"),
      target: self,
      action: #selector(toggleWhy)
    )
    why.isBordered = false
    why.contentTintColor = .controlAccentColor
    why.font = .systemFont(ofSize: 11.5)
    let hintText = vstack([wrapping(text, cardInner - 24, 12, .labelColor), why], 4)
    if showWhy {
      for (yes, line) in a.evidence {
        hintText.addArrangedSubview(hstack(
          [symbol(yes ? "checkmark" : "xmark", yes ? .systemGreen : .secondaryLabelColor, 10), wrapping(
            line,
            cardInner - 46,
            11.5
          )],
          6,
          .top
        ))
      }
      let r = wrapping(a.reasoning, cardInner - 24, 11.5)
      hintText.addArrangedSubview(r)
      hintText.setCustomSpacing(8, after: hintText.arrangedSubviews[hintText.arrangedSubviews.count - 2])
    }
    let hint = hstack([symbol(sym, color, 13), hintText], 8, .top)
    return card(1, t("選擇映像檔", "Choose an image"), done: true, [fileRow, hint])
  }

  func modeCard() -> NSView {
    let rows = WriteMode.allCases.map { m -> NSView in
      let row = OptionRow()
      row.selected = mode == m
      row.enabled = analysis?.available(m) ?? true
      row.onClick = { [weak self] in guard let self, !self.busy else { return }
        self.mode = m
        self.result = nil
        self.render()
      }
      var titleViews: [NSView] = [label(m.title, 13, .semibold, row.enabled ? .labelColor : .tertiaryLabelColor)]
      if let a = analysis, a.recommended == m, row.enabled {
        titleViews.append(Pill(t("建議", "Recommended")))
      }
      var detail = m.detail
      if !row.enabled, let reason = analysis?.unavailableReason(m) {
        detail += "\n" + t(
          "這個映像不適用：",
          "Not available for this image: "
        ) + reason
      }
      let text = vstack([hstack(titleViews, 8), wrapping(
        detail,
        cardInner - 60,
        12,
        row.enabled
          ? .secondaryLabelColor
          : .tertiaryLabelColor
      )], 4)
      pin(text, in: row, NSEdgeInsets(top: 12, left: 42, bottom: 12, right: 14))
      row.setAccessibilityLabel(m.title)
      options.append(row)
      return row
    }
    return card(2, t("寫入方式", "Write method"), done: analysis != nil, rows)
  }

  func usbCard() -> NSView {
    popup = NSPopUpButton()
    popup.target = self
    popup.action = #selector(usbChanged)
    popup.translatesAutoresizingMaskIntoConstraints = false
    popup.widthAnchor.constraint(equalToConstant: cardInner - 44).isActive = true
    let refresh = NSButton(
      image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: t("重新整理", "Refresh"))!,
      target: self,
      action: #selector(refreshUSB)
    )
    refresh.bezelStyle = .rounded
    refresh.toolTip = t("重新整理 USB 清單", "Refresh the USB list")
    lockable += [popup, refresh]
    let warn = hstack([
      symbol("exclamationmark.triangle", .systemOrange, 12),
      wrapping(t(
        "所選 USB 上的所有資料都會被清除。清單只列出外接 USB，內建磁碟和系統磁碟不會出現；插拔 USB 會自動更新。",
        "Everything on the selected drive will be erased. Only external USB drives are listed — internal and startup disks never appear. The list updates when you plug drives in or out."
      ), cardInner - 22, 11),
    ], 6, .top)
    return card(3, t("選擇 USB", "Choose a USB drive"), done: selected != nil, [hstack([popup, refresh], 8), warn])
  }

  func footer() -> NSView {
    progress = NSProgressIndicator()
    progress.style = .bar
    progress.isIndeterminate = false
    progress.minValue = 0
    progress.maxValue = 1
    progress.translatesAutoresizingMaskIntoConstraints = false
    progress.widthAnchor.constraint(equalToConstant: pageWidth).isActive = true
    statusIcon = symbol("arrow.right.circle", .secondaryLabelColor, 13)
    statusLabel = wrapping("", pageWidth - 24, 12, .labelColor)
    saveButton = NSButton(title: t("只另存映像…", "Save Image Only…"), target: self, action: #selector(saveImage))
    saveButton.bezelStyle = .rounded
    saveButton.toolTip = t("不寫入 USB，只把處理後的映像存成檔案。", "Save the prepared image as a file without writing a USB drive.")
    writeButton = NSButton(title: t("清除並寫入", "Erase and Write"), target: self, action: #selector(writeUSB))
    writeButton.bezelStyle = .rounded
    writeButton.keyEquivalent = "\r"
    writeButton.controlSize = .large
    saveButton.controlSize = .large
    let buttons = hstack([saveButton, spacer(), writeButton], 10)
    buttons.widthAnchor.constraint(equalToConstant: pageWidth).isActive = true
    let f = vstack([progress, hstack([statusIcon, statusLabel], 8, .top), buttons], 12)
    f.setCustomSpacing(18, after: f.arrangedSubviews[1])
    return f
  }

  /// Refreshes everything that changes without a full rebuild: USB list, status line, progress and enabled states.
  func updateControls() {
    popup.removeAllItems()
    if loadingUSBs && usbs.isEmpty {
      popup.addItem(withTitle: t("正在尋找 USB…", "Looking for USB drives…"))
    } else if usbs.isEmpty {
      popup.addItem(withTitle: usbError == nil
        ? t("沒有外接 USB — 插入後會自動出現", "No external USB drive — plug one in")
        : t("無法列出 USB", "Could not list USB drives"))
    } else {
      popup.addItem(withTitle: t("選擇要清除的 USB…", "Choose the drive to erase…"))
      popup.addItems(withTitles: usbs.map(\.label))
      if let i = usbs.firstIndex(where: { $0.registry == selected }) {
        popup.selectItem(at: i + 1)
      }
    }
    let status: (Level?, String)
    if busy {
      status = (nil, progressText)
    } else if let result {
      status = result
    } else if let usbError, usbs.isEmpty {
      status = (.bad, usbError)
    } else if analysis == nil {
      status = (nil, t("第 1 步：選擇或拖入映像檔。", "Step 1: choose or drop an image file."))
    } else if !modeAvailable {
      status = (
        .bad,
        t("這個映像不能使用「\(mode.title)」，請改用其他寫入方式。", "This image can't use \"\(mode.title)\". Choose another write method.")
      )
    } else if selectedUSB == nil {
      status = (nil, t("第 3 步：選擇要寫入的 USB。", "Step 3: choose the USB drive to write."))
    } else if !capacityOK {
      status = (
        .bad,
        t("USB 容量不足：映像需要約 ", "The drive is too small: the image needs about ") + sizeText(neededBytes) + t("。", ".")
      )
    } else if selectedUSB?.large == true {
      status = (
        .warn,
        t(
          "注意：所選磁碟超過 256 GB，可能是外接硬碟而不是隨身碟。確定沒選錯再繼續。",
          "Careful: the selected drive is over 256 GB and may be an external disk, not a USB stick. Double-check before continuing."
        )
      )
    } else {
      status = (
        .ok,
        t(
          "準備好了。按「清除並寫入」後會再確認一次，然後 macOS 會要求管理者密碼。",
          "Ready. After you click Erase and Write you'll confirm once more, then macOS asks for an administrator password."
        )
      )
    }
    let (sym, color) = levelSymbol(status.0)
    statusIcon.image = NSImage(systemSymbolName: busy ? "arrow.triangle.2.circlepath" : sym, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(
        pointSize: 13,
        weight: .medium
      ))
    statusIcon.contentTintColor = busy ? .controlAccentColor : color
    statusLabel.stringValue = status.1
    progress.isHidden = !busy && fraction == 0
    progress.doubleValue = fraction
    for c in lockable { c.isEnabled = !busy }
    if !busy {
      popup.isEnabled = !usbs.isEmpty
    }
    for o in options { o.alphaValue = busy ? 0.6 : 1 }
    saveButton.isEnabled = !busy && analysis != nil && modeAvailable
    writeButton.isEnabled = !busy && analysis != nil && modeAvailable && selectedUSB != nil && capacityOK
  }

  func showProgress(_ value: Double, _ text: String) {
    DispatchQueue.main.async { self.fraction = value
      self.progressText = text
      self.updateControls()
    }
  }

  @objc
  func languageChanged(_ sender: NSSegmentedControl) {
    lang = sender.selectedSegment == 0 ? .zh : .en
    UserDefaults.standard.set(lang.rawValue, forKey: "language")
    if let a = analysis {
      analysis = try? analyze(a.url)
    } // re-word the image hint
    result = nil
    buildMenu()
    render()
  }

  @objc
  func toggleWhy() {
    showWhy.toggle()
    render()
  }

  @objc
  func openPanel() {
    guard !busy else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = ["iso", "img", "bin", "raw", "dmg"].compactMap { UTType(filenameExtension: $0) }
    panel.message = t("選擇要寫入 USB 的映像檔", "Choose the image to write to USB")
    panel.beginSheetModal(for: window) {
      r in if r == .OK, let url = panel.url {
        self.choose(url)
      }
    }
  }

  func choose(_ url: URL) {
    guard !busy else { return }
    do { let a = try analyze(url)
      analysis = a
      mode = a.recommended
      result = nil
      fraction = 0
      render()
    } catch { alert(t("無法使用這個檔案", "Can't use this file"), error.localizedDescription) }
  }

  @objc
  func usbChanged() {
    let i = popup.indexOfSelectedItem
    selected = i > 0 && i <= usbs.count ? usbs[i - 1].registry : nil
    result = nil
    fraction = 0
    render()
  }

  func watchDisks() {
    guard let s = DASessionCreate(kCFAllocatorDefault) else { return }
    session = s
    let context = Unmanaged.passUnretained(self).toOpaque()
    let callback: @convention(c) (DADisk, UnsafeMutableRawPointer?) -> Void = { _, ctx in
      guard let ctx else { return }
      Unmanaged<App>.fromOpaque(ctx).takeUnretainedValue().scheduleRefresh()
    }
    DARegisterDiskAppearedCallback(s, nil, callback, context)
    DARegisterDiskDisappearedCallback(s, nil, callback, context)
    DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
  }

  func scheduleRefresh() {
    refreshWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.refreshUSB() }
    refreshWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
  }

  @objc
  func refreshUSB() {
    guard !busy, !previewMode else { return }
    DispatchQueue.global(qos: .userInitiated).async {
      let found = Result { try listUSBs().sorted { $0.bytes < $1.bytes } }
      DispatchQueue.main.async {
        guard !self.busy else { return }
        self.loadingUSBs = false
        switch found {
        case .success(let list): self.usbs = list
          self.usbError = nil

        case .failure(let e): self.usbs = []
          self.usbError = e.localizedDescription
        }
        if self.selectedUSB == nil, self.selected != nil {
          self.selected = nil
          self.render()
        } else {
          self.updateControls()
        }
      }
    }
  }

  func alert(_ title: String, _ text: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.alertStyle = .warning
    a.addButton(withTitle: t("好", "OK"))
    a.beginSheetModal(for: window)
  }

  func fail(_ error: Error) {
    busy = false
    fraction = 0
    logLine("failed: \(error.localizedDescription)")
    result = (.bad, error.localizedDescription)
    render()
    if error is PermissionBlocked {
      let a = NSAlert()
      a.alertStyle = .warning
      a.messageText = t("需要允許 USB Image Writer 存取磁碟", "Allow USB Image Writer to access disks")
      a.informativeText = error.localizedDescription + "\n\n" + t(
        "請到「系統設定 › 隱私權與安全性 › 完整磁碟取用權限」，打開 USB Image Writer（沒有的話按 + 加入），然後重新開啟 App 再寫入一次。USB 沒有被改動。",
        "Open System Settings › Privacy & Security › Full Disk Access, turn on USB Image Writer (add it with + if it isn't listed), then reopen the app and write again. The USB drive was not changed."
      )
      a.addButton(withTitle: t("打開隱私權設定", "Open Privacy Settings"))
      a.addButton(withTitle: t("好", "OK"))
      a.beginSheetModal(for: window) { r in
        if
          r == .alertFirstButtonReturn,
          let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        {
          NSWorkspace.shared.open(url)
        }
      }
      return
    }
    alert(
      t("沒有完成", "Not completed"),
      error.localizedDescription + "\n\n" + t("詳細紀錄：", "Details: ") + "~/Library/Logs/USB Image Writer.log"
    )
  }

  @objc
  func saveImage() {
    guard !busy, let a = analysis, modeAvailable else { return }
    let source = a.url
    let selectedMode = mode
    let panel = NSSavePanel()
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + (selectedMode == .hybrid
      ? "-usb.iso"
      : selectedMode == .fat32 ? "-fat32.img" : "-copy.img")
    panel.beginSheetModal(for: window) { r in
      guard r == .OK, let url = panel.url else { return }
      self.busy = true
      self.result = nil
      self.render()
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let message: String
          if selectedMode == .fat32 {
            message = try makeFAT32Image(source, url) { self.showProgress($0, $1) }
          } else {
            message = t("映像已另存。SHA-256：", "Image saved. SHA-256: ") +
              (try prepare(source, url, mode: selectedMode) { self.showProgress(
                $0,
                $1
              ) }).sha256
          }
          DispatchQueue.main.async {
            self.busy = false
            self.fraction = 0
            self.result = (.ok, message)
            self.render()
            NSWorkspace.shared.activateFileViewerSelecting([url])
          }
        } catch { DispatchQueue.main.async { self.fail(error) } }
      }
    }
  }

  @objc
  func writeUSB() {
    guard !busy, let a = analysis, modeAvailable, let target = selectedUSB, capacityOK else { return }
    let source = a.url
    let selectedMode = mode
    do { try validateTarget(source, target) } catch { fail(error)
      refreshUSB()
      return
    }
    let confirm = NSAlert()
    confirm.alertStyle = .critical
    confirm.messageText = t("要清除這顆 USB 嗎？", "Erase this USB drive?")
    confirm.informativeText = [
      "\(target.name)  ·  \(sizeText(target.bytes))  ·  \(target.id)",
      "",
      t("映像：", "Image: ") + source.lastPathComponent,
      t("方式：", "Method: ") + selectedMode.title,
      "",
      t(
        "這顆 USB 上的所有資料都會被覆寫，無法復原。寫入後會讀回驗證並自動退出。",
        "Everything on this drive will be overwritten and cannot be recovered. It is verified after writing and then ejected."
      ),
    ].joined(separator: "\n")
    if target.large {
      confirm.informativeText += "\n\n" + t(
        "⚠️ 這顆磁碟超過 256 GB，看起來比較像外接硬碟而不是隨身碟。請確認它真的是要清除的那一顆。",
        "⚠️ This drive is larger than 256 GB, so it looks more like an external disk than a USB stick. Make sure it is really the one to erase."
      )
    }
    confirm.addButton(withTitle: t("清除並寫入", "Erase and Write")).hasDestructiveAction = true
    confirm.addButton(withTitle: t("取消", "Cancel")).keyEquivalent = "\u{1b}"
    confirm.beginSheetModal(for: window) { r in
      guard r == .alertFirstButtonReturn else { self.result = (
        .info,
        t("已取消，USB 沒有被改動。", "Cancelled. The USB drive was not changed.")
      )
      self.updateControls()
      return
      }
      self.startWrite(source, target, selectedMode)
    }
  }

  func startWrite(_ source: URL, _ target: USB, _ selectedMode: WriteMode) {
    busy = true
    result = nil
    fraction = 0
    progressText = t("準備映像…", "Preparing image…")
    render()
    DispatchQueue.global(qos: .userInitiated).async {
      // Per-user private temp folder; the prepared copy is a clone, so it costs almost no space on APFS.
      let job = FileManager.default.temporaryDirectory.appendingPathComponent(
        "usb-image-writer-\(UUID().uuidString)",
        isDirectory: true
      )
      defer { try? FileManager.default.removeItem(at: job) }
      do {
        if selectedMode == .fat32 {
          let message = try writeFAT32(source, usbTarget(target), eject: true) { self.showProgress($0, $1) }
          DispatchQueue.main.async {
            self.busy = false
            self.fraction = 1
            self.selected = nil
            self.result = (.ok, message)
            self.render()
            self.refreshUSB()
          }
          return
        }
        try FileManager.default.createDirectory(
          at: job,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )
        let image = job.appendingPathComponent("prepared.img")
        let prepared = try prepare(source, image, mode: selectedMode) {
          self.showProgress($0 * 0.2, t("準備映像：", "Preparing: ") + $1)
        }
        try require(prepared.bytes <= target.bytes, t("USB 容量不足。", "The USB drive is too small."))
        let message = try flashImage(image, prepared, target) { self.showProgress(0.2 + 0.8 * $0, $1) }
        DispatchQueue.main.async {
          self.busy = false
          self.fraction = 1
          self.selected = nil
          self.result = (.ok, message)
          self.render()
          self.refreshUSB()
        }
      } catch is Cancelled {
        DispatchQueue.main.async {
          self.busy = false
          self.fraction = 0
          self.result = (.info, t("已取消授權，USB 沒有被改動。", "Authorization cancelled. The USB drive was not changed."))
          self.render()
          self.refreshUSB()
        }
      } catch { DispatchQueue.main.async { self.fail(error)
        self.refreshUSB()
      } }
    }
  }

  func windowShouldClose(_: NSWindow) -> Bool {
    !busy
  }

  func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
    busy ? .terminateCancel : .terminateNow
  }

  func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
    true
  }

  func preview(_ state: String, _ path: String) {
    let iso = URL(fileURLWithPath: "/Applications/linux-installer.iso")
    let demo = USB(id: "disk4", name: "SanDisk Ultra", tree: "preview", bytes: 30_752_000_000, registry: 1)
    loadingUSBs = false
    if state != "empty" {
      analysis = Analysis(
        url: iso,
        bytes: 5_922_201_600,
        isISO: true,
        label: "LINUX_INSTALL",
        hasBootSector: false,
        hasGPT: false,
        hasElTorito: true,
        hybridError: nil,
        isolinux: "ISOLINUX 4.05",
        fat32Error: nil
      )
      mode = .fat32
      usbs = [demo]
    }
    if state == "windows" {
      analysis = Analysis(
        url: URL(fileURLWithPath: "/Applications/windows.iso"),
        bytes: 5_400_000_000,
        isISO: true,
        label: "CCCOMA_X64FRE",
        hasBootSector: false,
        hasGPT: false,
        hasElTorito: true,
        hybridError: t("第一個開機入口不是 x86 BIOS（可能是 UEFI 專用 ISO）。", "The first boot entry is not x86 BIOS (the ISO may be UEFI-only).")
      )
      mode = .exact
    }
    if ["ready", "busy", "done", "why"].contains(state) {
      selected = 1
    }
    if state == "why" {
      showWhy = true
    }
    if state == "busy" {
      busy = true
      fraction = 0.56
      progressText = t("寫入 USB… ", "Writing to USB… ") + "2.86 GB / 5.93 GB"
    }
    if state == "done" {
      selected = nil
      fraction = 1
      result = (
        .ok,
        t(
          "完成：已寫入並讀回驗證（SHA-256 相符）。USB 已退出，可以拔除。",
          "Done: written and verified (SHA-256 matches). The USB drive was ejected and can be removed."
        )
      )
    }
    render()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      let v = self.page
      v.layoutSubtreeIfNeeded()
      if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
      }
      exit(0)
    }
  }
}

// MARK: - Self-test

func selfTest() throws {
  func expectFailure(_ what: String, _ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw Failure("not rejected: \(what)")
  }
  try expectFailure("partition") { _ = try usbInfo("disk0s1") }
  try expectFailure("path traversal") { _ = try usbInfo("../disk0") }
  try expectFailure("internal disk") { _ = try usbInfo("disk0") }
  try expectFailure("missing disk") { _ = try usbInfo("disk999") }
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-image-writer-test-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: dir) }
  let data = Data((0..<10_500_000).map { UInt8($0 % 251) })
  let input = dir.appendingPathComponent("input")
  let output = dir.appendingPathComponent("output")
  try data.write(to: input)
  let fd = open(output.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
  try require(fd >= 0, "test output")
  defer { close(fd) }
  let source = try FileHandle(forReadingFrom: input)
  defer { try? source.close() }
  let hash = try copyVerify(source, fd, UInt64(data.count)) { _, _ in }
  try require(hash == hex(SHA256.hash(data: data)), "copy/readback hash")
  try expectFailure("invalid hybrid input") { _ = try inspectISO(input) }

  // Exact mode: content preserved, tail zero-padded, no overwrite
  let raw = dir.appendingPathComponent("exact.img")
  let exact = try prepare(input, raw, mode: .exact) { _, _ in }
  let rawData = try Data(contentsOf: raw)
  try require(
    Data(rawData.prefix(data.count)) == data && rawData.count % 512 == 0 && !rawData.dropFirst(data.count)
      .contains(where: { $0 != 0 }),
    "exact mode changed content"
  )
  try require(
    exact.sourceSHA256 == hex(SHA256.hash(data: data)) && exact.sha256 == hex(SHA256.hash(data: rawData)),
    "exact mode SHA"
  )
  try expectFailure("existing output") { _ = try prepare(input, raw, mode: .exact) { _, _ in } }
  try require(try Data(contentsOf: raw) == rawData, "existing file damaged on refusal")

  // Analysis and recommendation
  let plain = try analyze(input)
  try require(!plain.isISO && !plain.usbReady && plain.recommended == .exact && !plain.hybridOK, "analysis of plain data")
  var mbr = data
  mbr[510] = 0x55
  mbr[511] = 0xaa
  let mbrFile = dir.appendingPathComponent("mbr.img")
  try mbr.write(to: mbrFile)
  try require(try analyze(mbrFile).usbReady && (try analyze(mbrFile)).recommended == .exact, "analysis of MBR image")

  // Compare: identical, then known differing ranges
  try require(try compare(input.path, raw.path).differing == 0, "compare identical prefix")
  var changed = data
  changed[440] ^= 1
  changed[441] ^= 1
  changed[442] ^= 1
  changed[443] ^= 1
  changed[5_000_000] ^= 0xff
  let changedFile = dir.appendingPathComponent("changed")
  try changed.write(to: changedFile)
  let diff = try compare(input.path, changedFile.path)
  try require(
    diff.differing == 5 && diff.ranges.count == 2 && diff.ranges[0] == (440, 4) && diff.ranges[1] == (5_000_000, 1),
    "compare ranges"
  )

  // authopen hands back a working descriptor (a file the user owns, so no password dialog)
  let viaAuth = dir.appendingPathComponent("authopen.bin")
  FileManager.default.createFile(atPath: viaAuth.path, contents: Data())
  let afd = try authopen(viaAuth.path)
  defer { close(afd) }
  try writeAll(afd, Data("authopen".utf8))
  try require(try Data(contentsOf: viaAuth) == Data("authopen".utf8), "authopen descriptor write")

  // Deterministic MBR id
  try require(
    try mbrID(input, bytes: 1) == (try mbrID(input, bytes: 1)) && (try mbrID(input, bytes: 1)) != (try mbrID(input, bytes: 2)),
    "deterministic MBR id"
  )
  print(
    "PASS: device guards, 10.5MB multi-buffer write/readback, exact copy padding/hash, invalid hybrid input, existing-output protection, image analysis, compare ranges, authopen descriptor, deterministic MBR id"
  )
}

// MARK: - Main

@main
enum Main {
  static func main() {
    let args = CommandLine.arguments
    do {
      if args.count == 2, args[1] == "--self-test" {
        try selfTest()
        return
      }
      if args.count == 2, args[1] == "--list-usbs" {
        print(String(data: try JSONEncoder().encode(listUSBs()), encoding: .utf8)!)
        return
      }
      if args.count == 5, args[1] == "--prepare", let mode = WriteMode(rawValue: args[2]), mode != .fat32 {
        let result = try prepare(URL(fileURLWithPath: args[3]), URL(fileURLWithPath: args[4]), mode: mode) { _, _ in }
        print(String(data: try JSONEncoder().encode(result), encoding: .utf8)!)
        return
      }
      if args.count == 3, args[1] == "--inspect" {
        let a = try analyze(URL(fileURLWithPath: args[2]))
        print(
          "size=\(a.bytes) iso=\(a.isISO) label=\(a.label) mbr=\(a.hasBootSector) gpt=\(a.hasGPT) eltorito=\(a.hasElTorito) isolinux=\(a.isolinux ?? "-") fat32_ok=\(a.fat32OK) hybrid_ok=\(a.hybridOK) recommended=\(a.recommended.rawValue)"
        )
        if let e = a.fat32Error {
          print("fat32_unavailable: \(e)")
        }
        if let e = a.hybridError {
          print("hybrid_unavailable: \(e)")
        }
        print("hint: \(a.hint.1)")
        return
      }
      if args.count == 4, args[1] == "--make-fat32-image" {
        print(try makeFAT32Image(URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3])) { f, m in
          FileHandle.standardError.write(Data("\r\(Int(f * 100))% \(m)        ".utf8))
        })
        return
      }
      if args.count == 4, args[1] == "--compare" {
        exit(try compareCommand(args[2], args[3]))
      }
      if args.count == 5, args[1] == "--check-target", let mode = WriteMode(rawValue: args[2]) {
        let source = URL(fileURLWithPath: args[3])
        if mode == .fat32 {
          if let e = try analyze(source).fat32Error {
            throw Failure(e)
          }
        } else {
          _ = try inspectImage(
            source,
            mode
          )
        }
        let usb = try usbInfo(args[4])
        try validateTarget(source, usb)
        print("PASS (read-only): \(usb.label)")
        return
      }
      let app = NSApplication.shared
      app.setActivationPolicy(.regular)
      let delegate = App()
      if let i = args.firstIndex(of: "--preview"), args.count > i + 1 {
        if args.count > i + 2, let l = Lang(rawValue: args[i + 2]) {
          lang = l
        }
        delegate.previewMode = true
        delegate.previewOut = args[i + 1]
        if args.count > i + 3 {
          delegate.previewState = args[i + 3]
        }
      } else if args.count > 1, args[1].hasPrefix("--") {
        throw Failure("""
          Usage:
            --prepare exact|hybrid INPUT OUTPUT   prepare an image file (never touches disks)
            --inspect IMAGE                       show what the app detects and recommends
            --make-fat32-image ISO OUT.img        build the Rufus-style FAT32 + SYSLINUX layout in a disk image file
            --compare A B                         byte-compare files or an external USB (diskN, needs sudo); read-only
            --list-usbs                           list eligible external USB drives
            --check-target exact|fat32|hybrid IMAGE diskN   read-only target check
            --self-test                           run built-in tests
            --preview OUT.png [zh|en] [empty|ready|why|windows|busy|done]   render a UI screenshot
          """)
      }
      app.delegate = delegate
      app.run()
    } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
}
