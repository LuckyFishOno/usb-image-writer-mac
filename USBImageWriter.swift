import AppKit
import CryptoKit
import Darwin
import DiskArbitration
import IOKit
import IOKit.pwr_mgt
import Security
import Sparkle
import UniformTypeIdentifiers
import UserNotifications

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
  guard let parent = info["ParentWholeDisk"] as? String, !parent.isEmpty else {
    throw Failure(t("無法確認卷宗所在的磁碟。", "Could not identify the disk containing the volume."))
  }
  guard let container = info["APFSContainerReference"] as? String else {
    try require((info["FilesystemType"] as? String)?.lowercased() != "apfs", t(
      "無法確認 APFS 容器，已停止。",
      "Could not identify the APFS container; stopped."
    ))
    return [parent]
  }
  let data = try run("/usr/sbin/diskutil", ["apfs", "list", "-plist", container], timeout: 20)
  let list = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  let item = (list?["Containers"] as? [[String: Any]])?.first { $0["ContainerReference"] as? String == container }
  return try apfsVolumeDisks(parent: parent, stores: item?["PhysicalStores"] as? [[String: Any]], lookup: diskInfo)
}

/// Every backing store must resolve before an APFS source or startup volume can be ruled out as a write target.
func apfsVolumeDisks(parent: String, stores: [[String: Any]]?, lookup: (String) throws -> [String: Any]) throws -> Set<String> {
  let unresolved = Failure(t("無法確認 APFS 的實體磁碟，已停止。", "Could not identify the disks backing the APFS volume; stopped."))
  guard let stores, !stores.isEmpty else { throw unresolved }
  var result: Set<String> = [parent]
  for store in stores {
    guard
      let id = store["DeviceIdentifier"] as? String, !id.isEmpty,
      let whole = try lookup(id)["ParentWholeDisk"] as? String,
      whole.range(of: "^disk[0-9]+$", options: .regularExpression) != nil,
      whole != parent
    else { throw unresolved }
    result.insert(whole)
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
    case .fat32: return "FAT32"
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
        "建立可讀寫的 FAT32 分割區，複製 ISO 檔案並安裝對應的 SYSLINUX。適用於 ISOLINUX 3.x、4.x 或 6.03 的 Linux ISO（Legacy BIOS）。",
        "Creates a writable FAT32 partition, copies the ISO files and installs the matching SYSLINUX boot loader. For Linux ISOs with ISOLINUX 3.x, 4.x or 6.03 (Legacy BIOS)."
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
  var alreadyHybrid = false

  var hybridOK: Bool {
    hybridError == nil
  }

  var fat32Error: String? {
    fat32Problem(self)
  }

  var fat32OK: Bool {
    fat32Error == nil
  }

  var fatBootloader: FATBootloader? {
    isolinux.flatMap(FATBootloader.init(isolinux:))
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
          ? t("可做 FAT32：", "FAT32 possible: ") + (isolinux ?? "") + " → SYSLINUX \(fatBootloader?.rawValue ?? "–")" + t(
            "，卷標 ",
            ", label "
          ) + label + t(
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

  func requiredBytes(for mode: WriteMode) -> UInt64 {
    if mode == .fat32 {
      return bytes + 64 * 1024 * 1024
    }
    let alignment: UInt64 = mode == .hybrid && !alreadyHybrid ? 255 * 63 * 512 : 512
    return bytes + (alignment - bytes % alignment) % alignment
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
      label = primaryVolumeLabel(pvd)
      elTorito = record.count == 2048 && record[0] == 0 && String(data: record[
        7..<30
      ], encoding: .ascii) == "EL TORITO SPECIFICATION"
    }
  }
  let boot = head.count >= 512 && head[510] == 0x55 && head[511] == 0xaa
  let gpt = head.count >= 520 && String(data: head[512..<520], encoding: .ascii) == "EFI PART"
  var hybridError: String?
  var alreadyHybrid = false
  if !isISO {
    hybridError = t("不是 ISO 9660 映像。", "Not an ISO 9660 image.")
  } else {
    do { alreadyHybrid = try inspectISO(url).hybrid } catch { hybridError = error.localizedDescription }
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
  a.alreadyHybrid = alreadyHybrid
  a.isolinux = elTorito ? isolinuxVersion(url) : nil
  return a
}

func primaryVolumeLabel(_ descriptor: Data) -> String {
  let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
  return String(data: descriptor[40..<72], encoding: .ascii)?.trimmingCharacters(in: padding) ?? ""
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

// MARK: - FATBootloader

enum FATBootloader: String {
  case legacy = "4.07"
  case version603 = "6.03"

  // MARK: Lifecycle

  init?(isolinux: String) {
    let version = isolinux.dropFirst("ISOLINUX ".count)
    if version == "6.03" {
      self = .version603
    } else if let major = Int(version.prefix(while: \.isNumber)), (3...4).contains(major) {
      self = .legacy
    } else {
      return nil
    }
  }

  // MARK: Internal

  var helperName: String {
    self == .legacy ? "syslinux-mac" : "syslinux-mac-\(rawValue)"
  }

  func coreModule() throws -> Data? {
    guard self == .version603 else { return nil }
    let module = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ldlinux-\(rawValue).c32")
    return try Data(contentsOf: module)
  }
}

func fat32Problem(_ a: Analysis) -> String? {
  guard a.isISO, a.hasElTorito else { return t("不是可開機的 ISO。", "Not a bootable ISO.") }
  guard let v = a.isolinux else { return t(
    "這個 ISO 不是用 ISOLINUX 開機（例如 Windows 或 GRUB 的 ISO）。",
    "This ISO doesn't boot with ISOLINUX (for example a Windows or GRUB ISO)."
  ) }
  guard a.fatBootloader != nil else { return v + t(
    " 需要相容的 SYSLINUX。目前的 FAT32 模式支援 ISOLINUX 3.x、4.x 和 6.03。",
    " needs a compatible SYSLINUX. FAT32 mode supports ISOLINUX 3.x, 4.x and 6.03."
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
  let label = primaryVolumeLabel(pvd)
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

// MARK: - ImageChecksum

struct ImageChecksum {
  enum Algorithm: String, CaseIterable {
    case sha256 = "SHA-256"
    case md5 = "MD5"

    var fileExtension: String {
      self == .sha256 ? "sha256" : "md5"
    }

    var length: Int {
      self == .sha256 ? 64 : 32
    }
  }

  let value: String
  let algorithm: Algorithm

  static func adjacent(to source: URL) throws -> ImageChecksum? {
    for algorithm in Algorithm.allCases {
      let urls = [source, source.deletingPathExtension()].map { $0.appendingPathExtension(algorithm.fileExtension) }
      var values = Set<String>()
      for url in Set(urls) where FileManager.default.fileExists(atPath: url.path) {
        guard
          let text = try readSmallText(url, limit: 1024 * 1024),
          let value = digest(in: text, name: source.lastPathComponent, algorithm: algorithm)
        else {
          throw Failure(t(
            "無法從「\(url.lastPathComponent)」讀取這個映像的校驗碼。",
            "Could not read a checksum for this image from “\(url.lastPathComponent)”."
          ))
        }
        values.insert(value)
      }
      if values.count > 1 {
        throw Failure(t("相鄰校驗碼檔的內容不一致。", "The adjacent checksum files disagree."))
      }
      if let value = values.first {
        return ImageChecksum(value: value, algorithm: algorithm)
      }
    }
    return nil
  }

  static func digest(in text: String, name: String, algorithm: Algorithm) -> String? {
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    let head = algorithm.fileExtension.uppercased() + " ("
    let values = lines.compactMap { line -> String? in
      if line.uppercased().hasPrefix(head), let separator = line.range(of: ") = ", options: .backwards) {
        let file = String(line[line.index(line.startIndex, offsetBy: head.count)..<separator.lowerBound])
        guard file == name || file == "./" + name else { return nil }
        return validDigest(String(line[separator.upperBound...]), algorithm)
      }
      let digest = String(line.prefix(algorithm.length))
      let suffix = line.dropFirst(digest.count)
      if suffix.isEmpty, lines.count == 1 {
        return validDigest(digest, algorithm)
      }
      guard suffix.first?.isWhitespace == true else { return nil }
      let file = String(suffix.drop(while: \.isWhitespace))
      let normalized = file.hasPrefix("*") ? String(file.dropFirst()) : file
      guard normalized == name || normalized == "./" + name else { return nil }
      return validDigest(digest, algorithm)
    }
    let unique = Set(values)
    return unique.count == 1 ? unique.first : nil
  }

  static func validDigest(_ digest: String, _ algorithm: Algorithm) -> String? {
    guard
      digest.utf8.count == algorithm.length,
      digest.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
    else { return nil }
    return digest.lowercased()
  }

  func verify(_ actual: String) throws {
    try require(actual == value, t(
      "映像的 \(algorithm.rawValue) 與相鄰校驗碼不符。請重新下載映像。",
      "The image's \(algorithm.rawValue) does not match the adjacent checksum. Download the image again."
    ))
  }
}

func readSmallText(_ url: URL, limit: Int) throws -> String? {
  let handle = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
  guard handle >= 0 else { return nil }
  let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
  defer { try? file.close() }
  var info = stat()
  guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
  let data = try file.read(upToCount: limit + 1) ?? Data()
  guard data.count <= limit else { return nil }
  return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
}

// MARK: - ImageStamp

struct ImageStamp: Equatable {
  init(_ source: URL) throws {
    var info = stat()
    try require(stat(source.path, &info) == 0, t("無法確認來源映像。", "Could not check the source image."))
    fields = [
      Int64(info.st_dev),
      Int64(bitPattern: info.st_ino),
      info.st_size,
      Int64(info.st_mtimespec.tv_sec),
      Int64(info.st_mtimespec.tv_nsec),
      Int64(info.st_ctimespec.tv_sec),
      Int64(info.st_ctimespec.tv_nsec),
    ]
  }

  let fields: [Int64]

  func check(_ source: URL) throws {
    try require(try self == ImageStamp(source), t("來源映像在處理期間被改動。", "The source image changed during processing."))
  }
}

func verifyAdjacentChecksum(_ source: URL, job: WriteJob?, progress: (Double, String) -> Void) throws -> ImageStamp? {
  guard let checksum = try ImageChecksum.adjacent(to: source) else { return nil }
  let stamp = try ImageStamp(source)
  progress(0, t("核對映像 \(checksum.algorithm.rawValue)…", "Checking image \(checksum.algorithm.rawValue)…"))
  let file = try FileHandle(forReadingFrom: source)
  defer { try? file.close() }
  var sha = SHA256()
  var md5 = Insecure.MD5()
  while let data = try file.read(upToCount: 8 * 1024 * 1024), !data.isEmpty {
    try job?.checkCancellation()
    if checksum.algorithm == .sha256 {
      sha.update(data: data)
    } else {
      md5.update(data: data)
    }
  }
  try checksum.verify(checksum.algorithm == .sha256 ? hex(sha.finalize()) : hex(md5.finalize()))
  try stamp.check(source)
  return stamp
}

// MARK: - Prepared

struct Prepared: Codable { let bytes: UInt64
  let sha256: String
  let sourceSHA256: String
}

func prepare(
  _ source: URL,
  _ output: URL,
  mode: WriteMode,
  job: WriteJob? = nil,
  progress: (Double, String) -> Void
) throws -> Prepared {
  let iso = try inspectImage(source, mode)
  let checksum = try ImageChecksum.adjacent(to: source)
  let stamp = try ImageStamp(source)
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
  var ownsOutput = false
  var finished = false
  defer {
    if ownsOutput && !finished {
      try? FileManager.default.removeItem(at: output)
    }
  }
  try job?.checkCancellation()
  progress(0.02, t("複製映像…", "Copying image…"))
  let cloned = source.path.withCString { s in output.path.withCString { d in clonefile(s, d, 0) } } == 0
  ownsOutput = cloned
  if !cloned {
    let src = try FileHandle(forReadingFrom: source)
    defer { try? src.close() }
    let fd = open(output.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    try require(fd >= 0, t("無法建立輸出檔。", "Could not create the output file."))
    ownsOutput = true
    let dst = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var total: UInt64 = 0
    while let b = try src.read(upToCount: 8 * 1024 * 1024), !b.isEmpty {
      try job?.checkCancellation()
      try dst.write(contentsOf: b)
      total += UInt64(b.count)
      progress(0.02 + 0.18 * Double(total) / Double(iso.bytes), t("複製映像…", "Copying image…"))
    }
    try dst.close()
  }
  try job?.checkCancellation()
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
  do {
    progress(0.22, mode == .hybrid ? t("加上 USB 開機區…", "Adding the USB boot sector…") : t("準備映像…", "Preparing image…"))
    if mode == .hybrid && !iso.hybrid {
      let id = try mbrID(source, bytes: iso.bytes)
      _ = try run("/usr/bin/perl", [(try perlURL()).path, "-h", "255", "-s", "63", "-id", String(id), output.path])
    }
    if (mode == .exact || iso.hybrid) && iso.bytes % 512 != 0 {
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
    var md5 = Insecure.MD5()
    let start: UInt64 = mode == .hybrid ? 512 : 0
    if start > 0 {
      let header = try src.read(upToCount: Int(start)) ?? Data()
      sh.update(data: header)
      if checksum?.algorithm == .md5 {
        md5.update(data: header)
      }
      dh.update(data: try dst.read(upToCount: Int(start)) ?? Data())
    }
    var position = start
    while position < iso.bytes {
      try job?.checkCancellation()
      let n = Int(min(UInt64(8 * 1024 * 1024), iso.bytes - position))
      let a = try src.read(upToCount: n) ?? Data()
      let b = try dst.read(upToCount: n) ?? Data()
      try require(a.count == n && a == b, t("處理過程改動了映像的資料區，已停止。", "Processing changed the image's data area; stopped."))
      sh.update(data: a)
      if checksum?.algorithm == .md5 {
        md5.update(data: a)
      }
      dh.update(data: b)
      position += UInt64(n)
      progress(0.25 + 0.7 * Double(position) / Double(iso.bytes), t("逐位元核對映像…", "Checking image byte for byte…"))
    }
    while let b = try dst.read(upToCount: 8 * 1024 * 1024), !b.isEmpty {
      try job?.checkCancellation()
      try require(!b.contains(where: { $0 != 0 }), t("映像尾端的填補不是零。", "The image's tail padding is not zero."))
      dh.update(data: b)
    }
    try require(
      try inspectImage(source, mode).bytes == iso.bytes,
      t("來源檔案在處理期間被改動。", "The source file changed during processing.")
    )
    let sourceHash = hex(sh.finalize())
    if let checksum {
      try checksum.verify(checksum.algorithm == .sha256 ? sourceHash : hex(md5.finalize()))
    }
    try stamp.check(source)
    try job?.checkCancellation()
    let result = Prepared(bytes: made.bytes, sha256: hex(dh.finalize()), sourceSHA256: sourceHash)
    progress(1, t("映像已準備好，內容核對通過。", "Image prepared and checked."))
    finished = true
    return result
  }
}

// MARK: - Comparison

struct Comparison { let length: UInt64
  let sizeA: UInt64
  let sizeB: UInt64
  let shaA: String
  let shaB: String
  let differing: UInt64
  let rangeCount: UInt64
  let ranges: [(UInt64, UInt64)]

  var matchesReference: Bool {
    sizeA <= sizeB && differing == 0
  }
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
  var rangeCount: UInt64 = 0
  var previousDifference: UInt64?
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
        if previousDifference.map({ $0 + 1 == at }) == true {
          if rangeCount <= 50 {
            ranges[ranges.count - 1].1 += 1
          }
        } else {
          rangeCount += 1
          if rangeCount <= 50 {
            ranges.append((at, 1))
          }
        }
        previousDifference = at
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
    rangeCount: rangeCount,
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
  if r.matchesReference {
    print(r.sizeA == r.sizeB ? "RESULT: IDENTICAL" : "RESULT: IDENTICAL over the full reference length")
    return 0
  }
  print("RESULT: DIFFERENT — \(r.differing) differing bytes in the compared prefix, \(r.rangeCount) range(s)")
  for (at, n) in r.ranges { print(String(format: "  0x%010llx – 0x%010llx  (%llu bytes)", at, at + n - 1, n)) }
  if r.rangeCount > 50 {
    print("  … \(r.rangeCount - 50) more range(s)")
  }
  return 2
}

// MARK: - Cancelled

struct Cancelled: Error { }

// MARK: - WriteJob

/// Cancellation is cooperative. The first destructive step and the final verification are atomic with respect to requests.
final class WriteJob {

  // MARK: Internal

  var canCancel: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !cancelled && !finishing
  }

  var needsRewrite: Bool {
    lock.lock()
    defer { lock.unlock() }
    return modified && !finishing
  }

  func requestCancellation() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !finishing else { return false }
    cancelled = true
    return true
  }

  func checkCancellation() throws {
    lock.lock()
    defer { lock.unlock() }
    if cancelled {
      throw Cancelled()
    }
  }

  func beginChangingDisk() throws {
    lock.lock()
    defer { lock.unlock() }
    if cancelled {
      throw Cancelled()
    }
    modified = true
  }

  func finishVerification() throws {
    lock.lock()
    defer { lock.unlock() }
    if cancelled {
      throw Cancelled()
    }
    finishing = true
  }

  // MARK: Private

  private let lock = NSLock()
  private var cancelled = false
  private var finishing = false
  private var modified = false

}

func preventIdleSleep() -> IOPMAssertionID? {
  var assertion: IOPMAssertionID = 0
  let status = IOPMAssertionCreateWithName(
    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
    IOPMAssertionLevel(kIOPMAssertionLevelOn),
    "USB Image Writer: writing and verifying USB" as CFString,
    &assertion
  )
  if status == kIOReturnSuccess {
    return assertion
  }
  logLine("could not prevent idle sleep: \(status)")
  return nil
}

// MARK: - TransferRate

struct TransferRate {
  let started = ProcessInfo.processInfo.systemUptime

  func detail(_ completed: UInt64, _ total: UInt64) -> String {
    let counts = "\(sizeText(completed)) / \(sizeText(total))"
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    guard elapsed >= 0.5, completed > 0, completed < total else { return counts }
    let rate = Double(completed) / elapsed
    let remaining = (Double(total - completed) / rate).rounded(.up)
    let formatter = DateComponentsFormatter()
    formatter.unitsStyle = .abbreviated
    formatter.allowedUnits = [.hour, .minute, .second]
    formatter.maximumUnitCount = 2
    guard let duration = formatter.string(from: remaining) else { return counts }
    return counts + " · \(sizeText(UInt64(rate)))/s · " + t("本階段約剩 \(duration)", "~\(duration) left in this step")
  }
}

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
  job: WriteJob? = nil,
  _ progress: (Double, String) throws -> Void
) throws -> String {
  var inputHash = SHA256()
  var readHash = SHA256()
  var total: UInt64 = 0
  let writeRate = TransferRate()
  while total < bytes {
    try job?.checkCancellation()
    let n = Int(min(UInt64(4 * 1024 * 1024), bytes - total))
    let b = try source.read(upToCount: n) ?? Data()
    try require(b.count == n, t("映像檔讀取不完整。", "The image could not be read completely."))
    try writeAll(fd, b)
    inputHash.update(data: b)
    total += UInt64(n)
    try progress(
      0.5 * Double(total) / Double(bytes),
      t("寫入 USB… ", "Writing to USB… ") + writeRate.detail(total, bytes)
    )
  }
  try require(fsync(fd) == 0, t("USB 同步失敗。", "Could not flush the USB drive."))
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法從 USB 讀回。", "Could not read back from the USB drive."))
  total = 0
  let readRate = TransferRate()
  var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
  while total < bytes {
    try job?.checkCancellation()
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
      t("讀回驗證… ", "Verifying… ") + readRate.detail(total, bytes)
    )
  }
  let a = hex(inputHash.finalize())
  let b = hex(readHash.finalize())
  try require(a == b, t("USB 讀回的 SHA-256 不符，請不要使用這顆 USB。", "The USB read-back SHA-256 does not match. Do not use this drive."))
  return a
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
  _ = try sameDrive() // nothing may change while the password dialog was open
  try job.checkCancellation()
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
    try job.beginChangingDisk()
    try writeAll(fd, Data(repeating: 0, count: Int(current.bytes - tail)))
  }
  try require(lseek(fd, 0, SEEK_SET) == 0, t("無法定位 USB 起點。", "Could not seek to the start of the USB drive."))
  let source = try FileHandle(forReadingFrom: image)
  defer { try? source.close() }
  try job.beginChangingDisk()
  let hash = try copyVerify(source, fd, prepared.bytes, job: job) { fraction, message in progress(fraction, message) }
  try require(
    hash == prepared.sha256,
    t("暫存映像在寫入期間被改動，USB 驗證未通過。", "The prepared image changed while writing; USB verification failed.")
  )
  try job.finishVerification()
  progress(1, t("退出 USB…", "Ejecting USB…"))
  close(fd)
  closed = true
  logLine("verified \(current.id): sha256=\(hash)")
  let eject = (try? sameDrive()) != nil && (try? run("/usr/sbin/diskutil", ["eject", "/dev/\(current.id)"], timeout: 60)) != nil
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
  let p = Process()
  let out = Pipe()
  let err = Pipe()
  p.executableURL = try helperURL(loader)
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
  try require(
    FileManager.default.createFile(atPath: to, contents: nil),
    t("無法在 USB 上建立檔案：", "Could not create a file on the USB drive: ") + to
  )
  let dst = try FileHandle(forWritingTo: URL(fileURLWithPath: to))
  defer { try? dst.close() }
  while let b = try src.read(upToCount: 8 * 1024 * 1024), !b.isEmpty { try dst.write(contentsOf: b)
    try progress(UInt64(b.count))
  }
  try dst.synchronize()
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
  try target.checkSame()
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
  sync()
  _ = try run("/usr/sbin/diskutil", ["unmount", partition], timeout: 120)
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
  let check = try mountPrivately(partition, at: mountFolder)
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

// MARK: - AppUpdates

final class AppUpdates: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
  var controller: SPUStandardUpdaterController?
  var pendingInstallation: (() -> Void)?

  var isBusy = false {
    didSet {
      guard !isBusy, pendingInstallation != nil else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.isBusy, let install = self.pendingInstallation else { return }
        self.pendingInstallation = nil
        install()
      }
    }
  }

  func start() {
    controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
  }

  func requireIdle() throws {
    try require(
      !isBusy,
      t("請等映像處理或 USB 寫入完成後再更新。", "Wait until image preparation or USB writing finishes before updating.")
    )
  }

  @objc
  func checkForUpdates(_ sender: Any?) {
    guard !isBusy, controller?.updater.canCheckForUpdates == true else { return }
    controller?.checkForUpdates(sender)
  }

  @objc
  func toggleAutomaticChecks(_ sender: NSMenuItem) {
    guard !isBusy, let updater = controller?.updater else { return }
    updater.automaticallyChecksForUpdates.toggle()
    sender.state = updater.automaticallyChecksForUpdates ? .on : .off
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    guard let updater = controller?.updater else { return false }
    if menuItem.action == #selector(toggleAutomaticChecks(_:)) {
      menuItem.state = updater.automaticallyChecksForUpdates ? .on : .off
      return !isBusy
    }
    return !isBusy && updater.canCheckForUpdates
  }

  func updater(_: SPUUpdater, mayPerform _: SPUUpdateCheck) throws {
    try requireIdle()
  }

  func postponeInstallation(_ install: @escaping () -> Void) -> Bool {
    guard isBusy else { return false }
    pendingInstallation = install
    return true
  }

  func updater(
    _: SPUUpdater,
    shouldPostponeRelaunchForUpdate _: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    postponeInstallation(installHandler)
  }
}

// MARK: - App

let pageWidth: CGFloat = 580
let cardInner: CGFloat = 580 - 36

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
  var window: NSWindow!
  let page = PageView()
  var analysis: Analysis?
  var mode = WriteMode.exact
  var usbs = [USB]()
  var selected: UInt64?
  var usbError: String?
  var loadingUSBs = true
  let updates = AppUpdates()
  var fraction = 0.0
  var progressText = ""
  var writeJob: WriteJob?
  var cancellingWrite = false
  var result: (Level, String)?
  var popup: NSPopUpButton!
  var progress: NSProgressIndicator!
  var statusIcon: NSImageView!
  var statusLabel: NSTextField!
  var writeButton: NSButton!
  var saveButton: NSButton!
  var cancelButton: NSButton!
  var lockable = [NSControl]()
  var options = [OptionRow]()
  var refreshWork: DispatchWorkItem?
  var session: DASession?
  var showWhy = false
  var previewMode = false
  var previewState = "ready"
  var previewOut = ""

  var busy = false {
    didSet { updates.isBusy = busy }
  }

  var selectedUSB: USB? {
    usbs.first { $0.registry == selected }
  }

  var modeAvailable: Bool {
    analysis?.available(mode) ?? (mode == .exact)
  }

  /// Upper bound of the prepared size; isohybrid pads to a 255×63 cylinder.
  var neededBytes: UInt64 {
    analysis?.requiredBytes(for: mode) ?? 0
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
      UNUserNotificationCenter.current().delegate = self
      watchDisks()
      refreshUSB()
    }
    render()
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if previewMode {
      preview(previewState, previewOut)
    } else {
      updates.start()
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
      withTitle: t("檢查更新…", "Check for Updates…"),
      action: #selector(AppUpdates.checkForUpdates(_:)),
      keyEquivalent: ""
    ).target = updates
    appMenu.addItem(
      withTitle: t("自動檢查更新", "Automatically Check for Updates"),
      action: #selector(AppUpdates.toggleAutomaticChecks(_:)),
      keyEquivalent: ""
    ).target = updates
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
    cancelButton = NSButton(title: t("取消寫入", "Cancel Write"), target: self, action: #selector(cancelWrite))
    cancelButton.bezelStyle = .rounded
    cancelButton.controlSize = .large
    let buttons = hstack([saveButton, spacer(), cancelButton, writeButton], 10)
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
      status = (
        nil,
        cancellingWrite
          ? t("正在停止，請等候並保持 USB 連接…", "Stopping. Keep the USB drive connected while the app finishes…")
          : progressText
      )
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
    cancelButton.isHidden = writeJob == nil
    cancelButton.isEnabled = writeJob?.canCancel == true
    if !previewMode {
      let badge = writeJob.map { _ in "\(Int(min(1, max(0, fraction)) * 100))%" }
      if NSApp.dockTile.badgeLabel != badge {
        NSApp.dockTile.badgeLabel = badge
      }
    }
  }

  func showProgress(_ value: Double, _ text: String) {
    DispatchQueue.main.async { self.fraction = value
      self.progressText = text
      self.updateControls()
    }
  }

  @objc
  func cancelWrite() {
    guard writeJob?.requestCancellation() == true else { return }
    cancellingWrite = true
    updateControls()
  }

  func notifyWriteFinished(_ target: USB) {
    let center = UNUserNotificationCenter.current()
    let content = UNMutableNotificationContent()
    content.title = t("USB 寫入完成", "USB write complete")
    content.body = t("已寫入並驗證「\(target.name)」。", "“\(target.name)” was written and verified.")
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    center.requestAuthorization(options: [.alert]) { granted, error in
      if let error {
        logLine("notification authorization: \(error.localizedDescription)")
      }
      guard granted else { return }
      center.add(request) { error in
        if let error {
          logLine("completion notification: \(error.localizedDescription)")
        }
      }
    }
  }

  func userNotificationCenter(
    _: UNUserNotificationCenter,
    willPresent _: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list])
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

  func fail(_ error: Error, needsRewrite: Bool = false) {
    busy = false
    fraction = 0
    logLine("failed: \(error.localizedDescription)")
    let rewrite = needsRewrite
      ? "\n\n" + t(
        "USB 已開始清除或寫入，需要完整重寫後才能使用。",
        "Erasing or writing had started. Rewrite the entire USB drive before using it."
      )
      : ""
    result = (.bad, error.localizedDescription + rewrite)
    render()
    if error is PermissionBlocked {
      let a = NSAlert()
      a.alertStyle = .warning
      a.messageText = t("需要允許 USB Image Writer 存取磁碟", "Allow USB Image Writer to access disks")
      a.informativeText = error.localizedDescription + "\n\n" + t(
        "請到「系統設定 › 隱私權與安全性 › 完整磁碟取用權限」，打開 USB Image Writer（沒有的話按 + 加入），然後重新開啟 App 再寫入一次。",
        "Open System Settings › Privacy & Security › Full Disk Access, turn on USB Image Writer (add it with + if it isn't listed), then reopen the app and write again."
      ) + rewrite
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
      error.localizedDescription + rewrite + "\n\n" + t("詳細紀錄：", "Details: ") + "~/Library/Logs/USB Image Writer.log"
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
    let selectedMode = mode
    busy = true
    result = nil
    fraction = 0
    progressText = t("檢查開機卷標…", "Checking boot labels…")
    render()
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Result { () throws -> String? in
        try validateTarget(a.url, target)
        guard a.isISO, !a.label.isEmpty else { return nil }
        do {
          let mismatches = try inspectBootLabels(a.url).subtracting([a.label]).sorted()
          guard !mismatches.isEmpty else { return nil }
          let labels = mismatches.prefix(4).joined(separator: ", ") + (mismatches.count > 4 ? "…" : "")
          return t(
            "開機設定引用的卷標（\(labels)）與寫入後的卷標「\(a.label)」不符。部分開機選項可能找不到安裝檔。",
            "Boot settings refer to volume labels (\(labels)) that differ from “\(a.label)”. Some boot entries may not find the installer."
          )
        } catch {
          logLine("boot label inspection: \(error.localizedDescription)")
          return t("無法檢查 ISO 的開機卷標設定。", "Could not check the ISO's boot label settings.")
        }
      }
      DispatchQueue.main.async {
        switch outcome {
        case .success(let warning): self.confirmWrite(a.url, target, selectedMode, warning: warning)
        case .failure(let error): self.fail(error)
          self.refreshUSB()
        }
      }
    }
  }

  func confirmWrite(_ source: URL, _ target: USB, _ selectedMode: WriteMode, warning: String?) {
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
    if let warning {
      confirm.informativeText += "\n\n" + warning
    }
    if target.large {
      confirm.informativeText += "\n\n" + t(
        "⚠️ 這顆磁碟超過 256 GB，看起來比較像外接硬碟而不是隨身碟。請確認它真的是要清除的那一顆。",
        "⚠️ This drive is larger than 256 GB, so it looks more like an external disk than a USB stick. Make sure it is really the one to erase."
      )
    }
    confirm.addButton(withTitle: t("清除並寫入", "Erase and Write")).hasDestructiveAction = true
    confirm.addButton(withTitle: t("取消", "Cancel")).keyEquivalent = "\u{1b}"
    confirm.beginSheetModal(for: window) { r in
      guard r == .alertFirstButtonReturn else { self.busy = false
        self.result = (
          .info,
          t("已取消，USB 沒有被改動。", "Cancelled. The USB drive was not changed.")
        )
        self.render()
        self.refreshUSB()
        return
      }
      self.startWrite(source, target, selectedMode)
    }
  }

  func startWrite(_ source: URL, _ target: USB, _ selectedMode: WriteMode) {
    busy = true
    let operation = WriteJob()
    writeJob = operation
    cancellingWrite = false
    result = nil
    fraction = 0
    progressText = t("準備映像…", "Preparing image…")
    render()
    DispatchQueue.global(qos: .userInitiated).async {
      let sleepAssertion = preventIdleSleep()
      defer {
        if let sleepAssertion {
          IOPMAssertionRelease(sleepAssertion)
        }
      }
      let outcome = Result { () throws -> String in
        try operation.checkCancellation()
        if selectedMode == .fat32 {
          return try writeFAT32(source, usbTarget(target), eject: true, operation: operation) { self.showProgress($0, $1) }
        }
        // Per-user private temp folder; the prepared copy is a clone, so it costs almost no space on APFS.
        let job = FileManager.default.temporaryDirectory.appendingPathComponent(
          "usb-image-writer-\(UUID().uuidString)",
          isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: job) }
        try FileManager.default.createDirectory(
          at: job,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )
        let image = job.appendingPathComponent("prepared.img")
        let prepared = try prepare(source, image, mode: selectedMode, job: operation) {
          self.showProgress($0 * 0.2, t("準備映像：", "Preparing: ") + $1)
        }
        try require(prepared.bytes <= target.bytes, t("USB 容量不足。", "The USB drive is too small."))
        return try flashImage(image, prepared, target, job: operation) { self.showProgress(0.2 + 0.8 * $0, $1) }
      }
      DispatchQueue.main.async {
        self.writeJob = nil
        self.cancellingWrite = false
        switch outcome {
        case .success(let message):
          self.busy = false
          self.fraction = 1
          self.selected = nil
          self.result = (.ok, message)
          self.render()
          self.notifyWriteFinished(target)

        case .failure(let error) where error is Cancelled:
          self.busy = false
          self.fraction = 0
          self.result = operation.needsRewrite
            ? (.warn, t("已停止。USB 已開始清除或寫入，需要完整重寫。", "Stopped. Erasing or writing had started. Rewrite the entire USB drive."))
            : (.info, t("已取消，USB 上的資料未改動。", "Cancelled. The USB drive's data was unchanged."))
          self.render()

        case .failure(let error):
          self.fail(error, needsRewrite: operation.needsRewrite)
        }
        self.refreshUSB()
      }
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
        label: "LINUX_MEDIA",
        hasBootSector: false,
        hasGPT: false,
        hasElTorito: true,
        hybridError: nil,
        isolinux: "ISOLINUX 4.05"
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
      mode = .exact
      busy = true
      writeJob = WriteJob()
      fraction = 0.56
      progressText = t(
        "寫入 USB… 2.86 GB / 5.93 GB · 25 MB/s · 本階段約剩 2 分鐘",
        "Writing to USB… 2.86 GB / 5.93 GB · 25 MB/s · ~2m left in this step"
      )
    }
    if state == "done" {
      mode = .exact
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
      do {
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { throw Failure("Could not capture the preview.") }
        v.cacheDisplay(in: v.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure("Could not encode the preview.") }
        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
        exit(0)
      } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
      }
    }
  }
}

// MARK: - Self-test

func selfTest(virtualISO: URL? = nil) throws {
  func expectFailure(_ what: String, _ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw Failure("not rejected: \(what)")
  }
  try expectFailure("partition") { _ = try usbInfo("disk0s1") }
  try expectFailure("path traversal") { _ = try usbInfo("../disk0") }
  try expectFailure("internal disk") { _ = try usbInfo("disk0") }
  try expectFailure("missing disk") { _ = try usbInfo("disk999") }
  let stores = [["DeviceIdentifier": "disk0s2"], ["DeviceIdentifier": "disk2s2"]]
  let backing = try apfsVolumeDisks(parent: "disk3", stores: stores) { id in
    ["ParentWholeDisk": id == "disk0s2" ? "disk0" : "disk2"]
  }
  try require(backing == ["disk0", "disk2", "disk3"], "APFS backing disks")
  try expectFailure("missing APFS stores") { _ = try apfsVolumeDisks(parent: "disk3", stores: nil) { _ in [:] } }
  try expectFailure("unresolved second APFS store") {
    _ = try apfsVolumeDisks(parent: "disk3", stores: stores) { id in id == "disk0s2" ? ["ParentWholeDisk": "disk0"] : [:] }
  }
  try require(try !startupDisks().isEmpty, "startup disk lookup")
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

  let checksum = dir.appendingPathComponent("input.sha256")
  let md5 = dir.appendingPathComponent("input.md5")
  let checked = dir.appendingPathComponent("checksummed.img")
  try Data("MD5 (input) = \(hex(Insecure.MD5.hash(data: data)))\n".utf8).write(to: md5)
  try Data("\(String(repeating: "0", count: 64))  input\n".utf8).write(to: checksum)
  do {
    _ = try prepare(input, checked, mode: .exact) { _, _ in }
    throw Failure("SHA-256 mismatch was ignored")
  } catch let error as Failure {
    try require(error.message == t(
      "映像的 SHA-256 與相鄰校驗碼不符。請重新下載映像。",
      "The image's SHA-256 does not match the adjacent checksum. Download the image again."
    ), "wrong checksum failure: \(error.message)")
  }
  try require(!FileManager.default.fileExists(atPath: checked.path), "invalid checksum left output behind")
  try FileManager.default.removeItem(at: checksum)
  try require(try verifyAdjacentChecksum(input, job: nil) { _, _ in } != nil, "BSD MD5 sidecar not verified")
  let sha = hex(SHA256.hash(data: data))
  try Data("\(String(repeating: "0", count: 64))  unrelated.iso\n\(sha) *input\n".utf8).write(to: checksum)
  try require(try prepare(input, checked, mode: .exact) { _, _ in }.sourceSHA256 == sha, "GNU checksum filename selection")

  let configTree = dir.appendingPathComponent("config-tree")
  let bootConfig = configTree.appendingPathComponent("BOOT/ISOLINUX/ISOLINUX.CFG")
  try FileManager.default.createDirectory(at: bootConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
  try FileManager.default.createDirectory(
    at: configTree.appendingPathComponent("isolinux.cfg"),
    withIntermediateDirectories: false
  )
  try FileManager.default.createSymbolicLink(at: bootConfig, withDestinationURL: input)
  try expectFailure("uncopyable boot configuration") { _ = try isolinuxConfig(scanTree(configTree.path).entries) }
  try FileManager.default.removeItem(at: bootConfig)
  try Data("DEFAULT menu.c32".utf8).write(to: bootConfig)
  try require(try isolinuxConfig(scanTree(configTree.path).entries) == "BOOT/ISOLINUX/ISOLINUX.CFG", "boot configuration path")

  let labels = try bootLabels(in: #"""
    LABEL menu-entry
    # append inst.stage2=hd:LABEL=IGNORE
    append initrd=initrd.img inst.stage2=hd:LABEL=INSTALL_15:/install.img
    linuxefi /vmlinuz root=live:CDLABEL=Linux\x20Media
    search --no-floppy --label --set=root 'Another Label'
    search --fs-uuid --set=root abcd
    """#)
  try require(labels == ["INSTALL_15", "Linux Media", "Another Label"], "boot config label detection: \(labels)")
  let cancelledBeforeErase = WriteJob()
  try require(cancelledBeforeErase.requestCancellation(), "pre-erase cancellation rejected")
  try expectFailure("write after pre-erase cancellation") { try cancelledBeforeErase.beginChangingDisk() }
  try require(!cancelledBeforeErase.needsRewrite, "untouched drive marked for rewrite")
  let cancelledDuringWrite = WriteJob()
  try cancelledDuringWrite.beginChangingDisk()
  try source.seek(toOffset: 0)
  try require(lseek(fd, 0, SEEK_SET) == 0, "test output seek")
  do {
    _ = try copyVerify(source, fd, UInt64(data.count), job: cancelledDuringWrite) { _, _ in
      _ = cancelledDuringWrite.requestCancellation()
    }
    throw Failure("raw copy continued after cancellation")
  } catch is Cancelled {
    try require(cancelledDuringWrite.needsRewrite, "partial USB copy not marked for rewrite")
    try require(lseek(fd, 0, SEEK_CUR) == 4 * 1024 * 1024, "raw copy wrote another block after cancellation")
  }
  let verified = WriteJob()
  try verified.beginChangingDisk()
  try verified.finishVerification()
  try require(!verified.requestCancellation() && !verified.needsRewrite, "verified drive can still be cancelled")

  if let virtualISO {
    let expectedLabel = try analyze(virtualISO).label
    try require(try inspectBootLabels(virtualISO).contains(expectedLabel), "fixture boot config label not recognized")
    let partial = dir.appendingPathComponent("partial.img")
    let operation = WriteJob()
    do {
      _ = try makeFAT32Image(virtualISO, partial, operation: operation) { fraction, _ in
        if fraction > 0, operation.needsRewrite {
          _ = operation.requestCancellation()
        }
      }
      throw Failure("FAT32 copy continued after cancellation")
    } catch is Cancelled {
      try require(operation.needsRewrite, "partial FAT32 write not marked for rewrite")
      try require(!FileManager.default.fileExists(atPath: partial.path), "cancelled virtual FAT32 image was not removed")
    }
    print("PASS: real ISO boot label detected, cancellation during virtual FAT32 copy and cleanup")
  }

  // Analysis and recommendation
  let plain = try analyze(input)
  try require(!plain.isISO && !plain.usbReady && plain.recommended == .exact && !plain.hybridOK, "analysis of plain data")
  try require(FATBootloader(isolinux: "ISOLINUX 4.05") == .legacy, "legacy installer selection")
  try require(FATBootloader(isolinux: "ISOLINUX 6.03") == .version603, "6.03 installer selection")
  try require(FATBootloader(isolinux: "ISOLINUX 6.04") == nil, "unsupported build accepted")
  var mbr = data
  mbr[510] = 0x55
  mbr[511] = 0xaa
  let mbrFile = dir.appendingPathComponent("mbr.img")
  try mbr.write(to: mbrFile)
  try require(try analyze(mbrFile).usbReady && (try analyze(mbrFile)).recommended == .exact, "analysis of MBR image")

  // Compare: identical, then known differing ranges
  try require(try compare(input.path, raw.path).matchesReference, "complete reference matches padded target")
  try require(try !compare(raw.path, input.path).matchesReference, "truncated target reported as identical")
  var aligned = try analyze(raw)
  try require(aligned.requiredBytes(for: .exact) == exact.bytes, "exact fit rejected")
  try require(plain.requiredBytes(for: .exact) == exact.bytes, "exact padding not counted")
  let cylinder: UInt64 = 255 * 63 * 512
  try require(plain.requiredBytes(for: .hybrid) == 2 * cylinder, "hybrid cylinder padding")
  aligned.alreadyHybrid = true
  try require(aligned.requiredBytes(for: .hybrid) == aligned.bytes, "already prepared hybrid padded again")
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
  for offset in stride(from: 0, to: 200, by: 2) { changed[offset] ^= 1 }
  try changed.write(to: changedFile)
  let fragmented = try compare(input.path, changedFile.path)
  try require(
    fragmented.rangeCount == 102 && fragmented.ranges.count == 50 && fragmented.differing == 105,
    "bounded difference report"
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

  // An update must wait for image preparation/write/read-back to finish before relaunching.
  let updates = AppUpdates()
  try updates.requireIdle()
  updates.isBusy = true
  try expectFailure("update while writing") { try updates.requireIdle() }
  var installed = false
  try require(updates.postponeInstallation { installed = true }, "update was not postponed")
  try require(!installed, "update interrupted a write")
  updates.isBusy = false
  updates.isBusy = true
  RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
  try require(!installed, "update interrupted a new write")
  updates.isBusy = false
  RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
  try require(installed && updates.pendingInstallation == nil, "deferred update did not resume")
  print(
    "PASS: device guards, 10.5MB multi-buffer write/readback, exact copy padding/hash, invalid hybrid input, existing-output protection, image analysis, compare ranges, authopen descriptor, deterministic MBR id, update/write exclusion and deferred installation"
  )
  print("PASS: adjacent SHA-256/MD5 checksums, boot labels, cancellation before erase, during raw copy, and after verification")
}

// MARK: - Main

@main
enum Main {
  static let usage = """
    Usage:
      --prepare exact|hybrid INPUT OUTPUT   prepare an image file (never touches disks)
      --inspect IMAGE                       show what the app detects and recommends
      --make-fat32-image ISO OUT.img        build a FAT32 + SYSLINUX layout in a disk image file
      --compare A B                         byte-compare files or an external USB (diskN, needs sudo); read-only
      --list-usbs                           list eligible external USB drives
      --check-target exact|fat32|hybrid IMAGE diskN   read-only target check
      --self-test [TEST_ISO]                run built-in tests (optional FAT32 virtual cancellation fixture)
      --preview OUT.png [zh|en] [empty|ready|why|windows|busy|done]   render a UI screenshot
    """

  static func main() {
    let args = CommandLine.arguments
    if args.count == 2, args[1] == "--help" {
      print(usage)
      return
    }
    do {
      if (2...3).contains(args.count), args[1] == "--self-test" {
        try selfTest(virtualISO: args.count == 3 ? URL(fileURLWithPath: args[2]) : nil)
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
        let analysis = try analyze(source)
        if let problem = analysis.unavailableReason(mode) {
          throw Failure(problem)
        }
        let usb = try usbInfo(args[4])
        try validateTarget(source, usb)
        try require(usb.bytes >= analysis.requiredBytes(for: mode), t("USB 容量不足。", "The USB drive is too small."))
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
        throw Failure(usage)
      }
      app.delegate = delegate
      app.run()
    } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
}
