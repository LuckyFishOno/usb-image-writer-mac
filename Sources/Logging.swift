import Foundation

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/USB Image Writer.log")
private let logLock = NSLock()

// Keep the current log and one previous generation. Diagnostics must not interrupt a write.
func appendLog(_ text: String, to url: URL, limit: Int = 2 * 1024 * 1024) throws {
  logLock.lock()
  defer { logLock.unlock() }
  let file = FileManager.default
  var line = Data(text.utf8.prefix(limit - 1))
  while String(data: line, encoding: .utf8) == nil { line.removeLast() }
  line.append(10)
  if file.fileExists(atPath: url.path) {
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    if size + line.count > limit {
      let previous = url.appendingPathExtension("1")
      // Replace only a file, never recursively remove an unexpected directory.
      guard rename(url.path, previous.path) == 0 else { throw Failure("Cannot rotate log file") }
    }
  }
  let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
  guard fd >= 0 else { throw Failure("Cannot open log file") }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  try handle.write(contentsOf: line)
  try handle.close()
}

func logLine(_ text: String) {
  try? appendLog("\(ISO8601DateFormatter().string(from: Date()))  \(text)", to: logURL)
}
