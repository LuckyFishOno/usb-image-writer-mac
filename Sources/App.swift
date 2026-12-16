import AppKit
import UserNotifications
import UniformTypeIdentifiers
import IOKit.pwr_mgt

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
  var lastProgress = -1.0
  var writeJob: WriteJob? {
    didSet {
      monitor?.invalidate()
      monitor = nil
      lastActivity = ProcessInfo.processInfo.systemUptime
      missingSamples = 0
      if writeJob != nil, !previewMode {
        monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.monitorTransfer() }
      }
    }
  }
  var monitor: Timer?
  var lastActivity = 0.0
  var missingSamples = 0
  var stageLabels = [NSTextField]()
  var percentage = NSTextField(labelWithString: "")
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

  var scanGeneration = 0
  var busy = false {
    didSet {
      updates.isBusy = busy
      if busy { scanGeneration += 1 }
      if oldValue && !busy { refreshUSB() }
    }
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

  @objc
  func openLog() {
    if !FileManager.default.fileExists(atPath: logURL.path) { logLine("Log opened") }
    if !NSWorkspace.shared.open(logURL) {
      alert(t("無法開啟日誌", "Could not open log"), logURL.path)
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
    fileMenu.addItem(withTitle: t("開啟日誌", "Open Log"), action: #selector(openLog), keyEquivalent: "").target = self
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
    let cancelTitle = writeJob?.savingImage == true ? t("取消另存", "Cancel Save") : t("取消寫入", "Cancel Write")
    cancelButton = NSButton(title: cancelTitle, target: self, action: #selector(cancelWrite))
    cancelButton.bezelStyle = .rounded
    cancelButton.controlSize = .large
    let buttons = hstack([saveButton, spacer(), cancelButton, writeButton], 10)
    buttons.widthAnchor.constraint(equalToConstant: pageWidth).isActive = true
    var rows = [NSView]()
    stageLabels = []
    if let job = writeJob, !job.savingImage {
      stageLabels = WriteStage.allCases.map { label($0.title, 12, .medium) }
      percentage = label("0%", 12, .semibold)
      percentage.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
      let stages = hstack(stageLabels + [spacer(), percentage], 16)
      stages.widthAnchor.constraint(equalToConstant: pageWidth).isActive = true
      rows.append(stages)
    }
    rows += [progress, hstack([statusIcon, statusLabel], 8, .top), buttons]
    let f = vstack(rows, 12)
    f.setCustomSpacing(18, after: rows[rows.count - 2])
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
          ? (writeJob?.savingImage == true
            ? t("正在取消另存並清理檔案…", "Cancelling save and cleaning up…")
            : t("正在停止，請等候並保持 USB 連接…", "Stopping. Keep the USB drive connected while the app finishes…"))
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
    updateTransferIndicators()
  }

  func updateTransferIndicators() {
    if let job = writeJob, !stageLabels.isEmpty {
      let active = job.stage.rawValue
      for (index, item) in stageLabels.enumerated() {
        let prefix = index < active ? "✓ " : "\(index + 1) "
        item.stringValue = prefix + WriteStage.allCases[index].title
        item.textColor = index < active ? .systemGreen : index == active ? .controlAccentColor : .secondaryLabelColor
      }
      percentage.stringValue = "\(Int(fraction * 100))%"
    }
    cancelButton.isEnabled = writeJob?.canCancel == true
    if !previewMode {
      let badge = writeJob.map { _ in "\(Int(min(1, max(0, fraction)) * 100))%" }
      if NSApp.dockTile.badgeLabel != badge {
        NSApp.dockTile.badgeLabel = badge
      }
    }
  }

  // This timer never opens or writes the disk. A stalled syscall must return before
  // the worker can close descriptors, clean up and release the UI.
  func monitorTransfer() {
    guard let job = writeJob else { return }
    if !job.savingImage, job.stage != .eject, let target = selectedUSB {
      if let current = try? registryID(target.id) {
        missingSamples = 0
        if current != target.registry { job.deviceLost() }
      } else {
        missingSamples += 1
        if missingSamples >= 2 { job.deviceLost() }
      }
    }
    if job.disconnected {
      statusLabel.stringValue = t("USB 已離線或被更換，正在停止作業…", "USB disconnected or changed. Stopping…")
      updateTransferIndicators()
      return
    }
    let seconds = Int(ProcessInfo.processInfo.systemUptime - lastActivity)
    guard seconds >= 30 else { return }
    if job.stage == .prepare && progressText == t("等待管理者授權…", "Waiting for administrator authorization…") { return }
    if cancellingWrite {
      statusLabel.stringValue = t("已要求取消，等待系統結束目前操作（\(seconds) 秒）…", "Cancellation requested. Waiting for macOS (\(seconds)s)…")
    } else {
      statusLabel.stringValue = t("已 \(seconds) 秒未更新進度，仍在等待系統回應。請保持連接。", "No progress for \(seconds)s. Waiting for macOS. Keep the drive connected.")
    }
  }

  func showProgress(_ value: Double, _ text: String) {
    // A single save/write worker owns progress until it returns to the main queue.
    let now = ProcessInfo.processInfo.systemUptime
    guard value <= 0 || value == 0.2 || value == 0.5 || abs(value - 0.6) < 1e-10 || value >= 1 || now - lastProgress >= 0.2 else { return }
    lastProgress = now
    DispatchQueue.main.async {
      guard let job = self.writeJob, !job.disconnected else { return }
      self.lastActivity = ProcessInfo.processInfo.systemUptime
      self.fraction = min(0.99, value)
      self.progressText = text
      self.progress.doubleValue = self.fraction
      if !self.cancellingWrite { self.statusLabel.stringValue = text }
      self.updateTransferIndicators()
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
    if let url = analysis?.url {
      buildMenu()
      choose(url, preservingMode: true)
      return
    }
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

  func choose(_ url: URL, preservingMode: Bool = false) {
    guard !busy else { return }
    busy = true
    result = nil
    fraction = 0
    progressText = t("分析映像檔…", "Analyzing image…")
    render()
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Result { try analyze(url) }
      DispatchQueue.main.async {
        self.busy = false
        switch outcome {
        case .success(let image):
          self.analysis = image
          if !preservingMode { self.mode = image.recommended }
          self.render()
        case .failure(let error):
          self.analysis = nil
          self.render()
          logLine("analysis: \(error.localizedDescription)")
          self.alert(t("無法使用這個檔案", "Can't use this file"), userMessage(error))
        }
      }
    }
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
    scanGeneration += 1
    let generation = scanGeneration
    DispatchQueue.global(qos: .userInitiated).async {
      let found = Result { try listUSBs().sorted { $0.bytes < $1.bytes } }
      DispatchQueue.main.async {
        guard !self.busy, generation == self.scanGeneration else { return }
        self.loadingUSBs = false
        switch found {
        case .success(let list): self.usbs = list
          self.usbError = nil

        case .failure(let e): self.usbs = []
          logLine("USB scan: \(e.localizedDescription)")
          self.usbError = userMessage(e)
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
    let rewrite = needsRewrite && !(error is VerificationMountError)
      ? "\n\n" + t(
        "USB 可能已部分清除或寫入。使用前請完整重寫。",
        "The drive may be partially erased or written. Rewrite it completely before use."
      )
      : ""
    let explanation = userMessage(error)
    result = (.bad, explanation + rewrite)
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
      explanation + rewrite + "\n\n" + t("詳細紀錄：", "Details: ") + "~/Library/Logs/USB Image Writer.log"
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
      guard !self.busy else { return }
      let operation = WriteJob(savingImage: true)
      self.writeJob = operation
      self.cancellingWrite = false
      self.busy = true
      self.fraction = 0
      self.progressText = t("另存映像…", "Saving image…")
      self.result = nil
      self.render()
      DispatchQueue.global(qos: .userInitiated).async {
        let outcome = Result { () throws -> String in
          if selectedMode == .fat32 {
            return try makeFAT32Image(source, url, operation: operation) { self.showProgress($0, $1) }
          }
          let saved = try prepare(source, url, mode: selectedMode, job: operation) { self.showProgress($0, $1) }
          return t("映像已另存。SHA-256：", "Image saved. SHA-256: ") + saved.sha256
        }
        DispatchQueue.main.async {
          self.writeJob = nil
          self.cancellingWrite = false
          self.fraction = 0
          switch outcome {
          case .success(let message):
            self.busy = false
            self.result = (.ok, message)
            self.render()
            NSWorkspace.shared.activateFileViewerSelecting([url])
          case .failure(let error) where error is Cancelled:
            self.busy = false
            self.result = (.info, t("已取消另存映像。", "Image save cancelled."))
            self.render()
          case .failure(let error):
            self.fail(error)
          }
        }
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
      }.map { message in
        let summary = operation.summary()
        logLine("verified \(target.id): \(summary)")
        return message + "\n" + summary
      }
      DispatchQueue.main.async {
        self.writeJob = nil
        self.cancellingWrite = false
        if case .failure = outcome, (try? registryID(target.id)) != target.registry { operation.deviceLost() }
        if operation.disconnected {
          if case .failure(let underlying) = outcome { logLine("disconnect: \(underlying.localizedDescription)") }
          self.fail(DriveDisconnected(), needsRewrite: operation.needsRewrite)
          return
        }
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
    if state == "saving" {
      busy = true
      writeJob = WriteJob(savingImage: true)
      fraction = 0.36
      progressText = t("逐位元核對映像…", "Checking image byte for byte…")
    }
    if state == "busy" {
      mode = .exact
      busy = true
      writeJob = WriteJob()
      writeJob?.stage = .write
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
        ) + "\n" + t("總耗時 26 分 8 秒 · 平均寫入 4.8 MB/s", "Total time 26m 8s · Average write 4.8 MB/s")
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
