import AppKit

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
      --preview OUT.png [zh|en] [empty|ready|why|windows|busy|saving|done]   render a UI screenshot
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
