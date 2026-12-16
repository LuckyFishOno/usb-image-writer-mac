import Foundation
import IOKit.pwr_mgt

// MARK: - Cancelled

struct Cancelled: Error { }

enum WriteStage: Int, CaseIterable {
  case prepare, write, sync, verify, eject

  var title: String {
    switch self {
    case .prepare: return t("準備", "Prepare")
    case .write: return t("寫入", "Write")
    case .sync: return t("同步", "Flush")
    case .verify: return t("驗證", "Verify")
    case .eject: return t("退出", "Eject")
    }
  }
}

// MARK: - WriteJob

/// Cancellation is cooperative. The first destructive step and the final verification are atomic with respect to requests.
final class WriteJob {
  let savingImage: Bool
  private let started = ProcessInfo.processInfo.systemUptime
  // Only the transfer worker records and reads timing, before reporting completion.
  private var average: Double?

  init(savingImage: Bool = false) {
    self.savingImage = savingImage
  }

  func recordWrite(bytes: UInt64, since start: TimeInterval) {
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    if elapsed > 0 { average = Double(bytes) / elapsed }
  }

  func summary() -> String {
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    let duration = transferDuration(elapsed)
    var text = t("總耗時 ", "Total time ") + duration
    if let average {
      text += t(" · 平均寫入 ", " · Average write ") + speedText(average)
    }
    return text
  }


  // MARK: Internal

  var stage: WriteStage {
    get { lock.lock(); defer { lock.unlock() }; return currentStage }
    set { lock.lock(); defer { lock.unlock() }; currentStage = newValue }
  }

  var disconnected: Bool {
    lock.lock()
    defer { lock.unlock() }
    return lostDevice
  }

  // A verified drive disappearing during ejection is expected.
  func deviceLost() {
    lock.lock()
    defer { lock.unlock() }
    if !finishing && !savingImage { lostDevice = true }
  }

  var canCancel: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !cancelled && !finishing && !lostDevice
  }

  var needsRewrite: Bool {
    lock.lock()
    defer { lock.unlock() }
    return modified && !finishing
  }

  func requestCancellation() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !finishing && !lostDevice else { return false }
    cancelled = true
    return true
  }

  func checkCancellation() throws {
    lock.lock()
    defer { lock.unlock() }
    if lostDevice { throw DriveDisconnected() }
    if cancelled {
      throw Cancelled()
    }
  }

  func beginChangingDisk() throws {
    lock.lock()
    defer { lock.unlock() }
    if lostDevice { throw DriveDisconnected() }
    if cancelled {
      throw Cancelled()
    }
    modified = true
  }

  func finishVerification() throws {
    lock.lock()
    defer { lock.unlock() }
    if lostDevice { throw DriveDisconnected() }
    if cancelled {
      throw Cancelled()
    }
    finishing = true
  }

  // MARK: Private

  private let lock = NSLock()
  private var currentStage = WriteStage.prepare
  private var lostDevice = false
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

func transferDuration(_ seconds: TimeInterval) -> String {
  let n = max(1, Int(seconds.rounded(.up)))
  let h = n / 3600, m = n / 60 % 60, s = n % 60
  if h > 0 { return t("\(h) 小時 \(m) 分", "\(h)h \(m)m") }
  if m > 0 { return t("\(m) 分 \(s) 秒", "\(m)m \(s)s") }
  return t("\(s) 秒", "\(s)s")
}

func speedText(_ rate: Double) -> String {
  rate >= 1_000_000 ? String(format: "%.1f MB/s", rate / 1_000_000) : sizeText(UInt64(rate)) + "/s"
}

struct TransferRate {
  let started: TimeInterval
  private var lastTime: TimeInterval
  private var lastBytes: UInt64 = 0
  private(set) var rate: Double?

  init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    started = now
    lastTime = now
  }

  // Sample at most once per second. Weight by elapsed time so frequent callbacks
  // and long pauses both contribute proportionally to the eight-second smoothing.
  mutating func sample(_ completed: UInt64, now: TimeInterval) {
    let elapsed = now - lastTime
    guard elapsed >= 1, completed >= lastBytes else { return }
    let recent = Double(completed - lastBytes) / elapsed
    let weight = 1 - exp(-elapsed / 8)
    rate = rate.map { $0 + weight * (recent - $0) } ?? recent
    lastTime = now
    lastBytes = completed
  }

  mutating func detail(_ completed: UInt64, _ total: UInt64) -> String {
    let counts = "\(sizeText(completed)) / \(sizeText(total))"
    sample(completed, now: ProcessInfo.processInfo.systemUptime)
    guard let rate, rate > 0, completed < total else { return counts }
    let duration = transferDuration(Double(total - completed) / rate)
    return counts + " · " + speedText(rate) + " · " + t("本階段約剩 \(duration)", "~\(duration) left in this step")
  }
}
