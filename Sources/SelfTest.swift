import AppKit
import CryptoKit
import Security
import Sparkle
import DiskArbitration

// MARK: - Self-test

func selfTest(virtualISO: URL? = nil) throws {
  func expectFailure(_ what: String, _ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw Failure("not rejected: \(what)")
  }
  let originalLanguage = lang
  for language in [Lang.zh, .en] {
    lang = language
    let busy = userMessage(Failure("Error: -69888: Couldn't unmount disk"))
    try require(busy.contains("-69888") && busy.contains(t("卸載", "unmounted")), "localized unmount diagnostic")
    let io = userMessage(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
    try require(io.contains(t("讀寫", "I/O")), "localized I/O error")
    let timeout = userMessage(Failure("Timed out: diskutil"))
    try require(timeout.contains(t("時限", "timed out")), "localized timeout")
  }
  lang = originalLanguage
  let lost = WriteJob()
  lost.deviceLost()
  try expectFailure("erase after disconnect") { try lost.beginChangingDisk() }
  try require(!lost.needsRewrite, "lost before erase")
  let interrupted = WriteJob()
  try interrupted.beginChangingDisk()
  interrupted.deviceLost()
  try expectFailure("verify after disconnect") { try interrupted.finishVerification() }
  try require(interrupted.needsRewrite && !interrupted.canCancel, "lost during write")
  let ejected = WriteJob()
  try ejected.finishVerification()
  ejected.deviceLost()
  try require(!ejected.disconnected, "normal eject flagged as lost")
  print("PASS: bilingual diagnostics, device loss before and during write, normal ejection")
  let fixtureDisk = DiskTarget(id: "disk99", bytes: 1024, checkSame: {}, authorize: { throw Failure("unexpected authorization") })
  var mounted = false
  var actual = ["MountPoint": "/Volumes/Test", "DeviceIdentifier": "disk99s1", "ParentWholeDisk": "disk99", "VolumeUUID": "A"]
  func resolveFixture() throws -> String {
    try verificationRoot(fixtureDisk, partition: "disk99s1", folder: "/private/test", uuid: "A",
                         info: { _ in mounted ? actual : [:] }, mount: { _, _ in mounted = true; throw Failure("auto-mounted") })
  }
  try require(try resolveFixture() == "/Volumes/Test", "auto-mount race")
  actual["VolumeUUID"] = "B"
  try expectFailure("wrong volume UUID") { _ = try resolveFixture() }
  actual["VolumeUUID"] = "A"
  actual["DeviceIdentifier"] = "disk99s2"
  try expectFailure("wrong partition") { _ = try resolveFixture() }
  print("PASS: auto-mounted read-back, wrong UUID and partition rejection")
  let pendingWrite = WriteJob()
  var attempts = 0
  var checks = 0
  try unmountBeforeWrite("fixture", job: pendingWrite, checkSame: { checks += 1 }, progress: { _, _ in },
                         wait: { _ in }, unmount: { _ in
    attempts += 1
    if attempts < 3 { throw Failure("busy fixture") }
  })
  try require(attempts == 3 && checks == 4 && !pendingWrite.needsRewrite, "unmount retry checks")
  attempts = 0
  try expectFailure("persistent busy drive") {
    try unmountBeforeWrite("fixture", job: pendingWrite, checkSame: {}, progress: { _, _ in },
                           wait: { _ in }, unmount: { _ in attempts += 1; throw Failure("busy fixture") })
  }
  try require(attempts == 3 && !pendingWrite.needsRewrite, "busy drive marked modified")
  attempts = 0
  try expectFailure("cancel during unmount retry") {
    try unmountBeforeWrite("fixture", job: pendingWrite, checkSame: {}, progress: { _, _ in },
                           wait: { _ in _ = pendingWrite.requestCancellation() },
                           unmount: { _ in attempts += 1; throw Failure("busy fixture") })
  }
  try require(attempts == 1 && !pendingWrite.needsRewrite, "retried despite cancellation")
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
  var sampleRate = TransferRate(now: 0)
  sampleRate.sample(100, now: 1)
  sampleRate.sample(1100, now: 1.5)
  try require(sampleRate.rate == 100, "sampling interval")
  sampleRate.sample(1100, now: 2)
  try require((101...300).contains(sampleRate.rate ?? 0), "speed smoothing")
  let testLog = dir.appendingPathComponent("test.log")
  for text in ["first", "second", "third"] { try appendLog(text, to: testLog, limit: 8) }
  try require(try String(contentsOf: testLog, encoding: .utf8) == "third\n", "current log")
  try require(try String(contentsOf: testLog.appendingPathExtension("1"), encoding: .utf8) == "second\n", "previous log")
  let blockedLog = dir.appendingPathComponent("blocked.log")
  let occupied = blockedLog.appendingPathExtension("1")
  try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
  try appendLog("first", to: blockedLog, limit: 8)
  try expectFailure("log rotation into directory") { try appendLog("second", to: blockedLog, limit: 8) }
  try require(FileManager.default.fileExists(atPath: occupied.path), "log rotation removed directory")
  let save = WriteJob(savingImage: true)
  let partialSave = dir.appendingPathComponent("partial-save.img")
  do {
    _ = try prepare(input, partialSave, mode: .exact, job: save) { fraction, _ in
      if fraction >= 0.22 { _ = save.requestCancellation() }
    }
    throw Failure("save continued after cancellation")
  } catch is Cancelled {
    try require(!FileManager.default.fileExists(atPath: partialSave.path), "partial save left behind")
  }
  let saved = WriteJob(savingImage: true)
  _ = try prepare(input, partialSave, mode: .exact, job: saved) { _, _ in }
  try require(!saved.requestCancellation(), "late save cancellation accepted")
  print("PASS: rate smoothing, log rotation, save cancellation, cleanup and commit")
  let fd = open(output.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
  try require(fd >= 0, "test output")
  defer { close(fd) }
  let source = try FileHandle(forReadingFrom: input)
  defer { try? source.close() }
  let stages = WriteJob()
  var seen = [WriteStage]()
  let hash = try copyVerify(source, fd, UInt64(data.count), job: stages) { _, _ in
    if seen.last != stages.stage { seen.append(stages.stage) }
  }
  try require(seen == [.write, .sync, .verify], "raw phase order")
  try require(hash == hex(SHA256.hash(data: data)), "copy/readback hash")
  try source.seek(toOffset: 0)
  try require(lseek(fd, 0, SEEK_SET) == 0, "rewind for truncated input")
  try expectFailure("short prefetch") {
    _ = try copyVerify(source, fd, UInt64(data.count + 1)) { _, _ in }
  }
  for length in [0, 4096, data.count] {
    let original = dir.appendingPathComponent("src-\(length)")
    let duplicate = dir.appendingPathComponent("dst-\(length)")
    try data.prefix(length).write(to: original)
    try copyFile(original.path, duplicate.path) { _ in }
    try expectFailure("FAT destination collision") {
      try copyFile(original.path, duplicate.path) { _ in }
    }
    try require(try sameContent(original.path, duplicate.path) { _ in }, "file copy mismatch")
  }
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
