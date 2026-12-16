import Foundation
import DiskArbitration
import IOKit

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
