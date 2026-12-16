import Foundation
import CryptoKit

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
    // Commit a saved image atomically with respect to cancellation. A temporary
    // image for a physical write must remain cancellable through read-back.
    if job?.savingImage == true { try job?.finishVerification() }
    let result = Prepared(bytes: made.bytes, sha256: hex(dh.finalize()), sourceSHA256: sourceHash)
    progress(1, t("映像已準備好，內容核對通過。", "Image prepared and checked."))
    finished = true
    return result
  }
}
