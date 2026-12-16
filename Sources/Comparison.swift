import Foundation
import CryptoKit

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
