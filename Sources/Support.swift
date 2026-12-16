import Foundation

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

func run(_ path: String, _ args: [String], timeout: TimeInterval? = nil, inputFD: Int32? = nil) throws -> Data {
  let p = Process()
  let output = Pipe()
  let errors = Pipe()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = args
  if let inputFD { p.standardInput = FileHandle(fileDescriptor: inputFD, closeOnDealloc: false) }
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
