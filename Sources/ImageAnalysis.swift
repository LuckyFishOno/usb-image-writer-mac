import Foundation
import CryptoKit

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
