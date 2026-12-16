import AppKit
import Sparkle

// MARK: - AppUpdates

final class AppUpdates: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
  var controller: SPUStandardUpdaterController?
  var pendingInstallation: (() -> Void)?

  var isBusy = false {
    didSet {
      guard !isBusy, pendingInstallation != nil else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.isBusy, let install = self.pendingInstallation else { return }
        self.pendingInstallation = nil
        install()
      }
    }
  }

  func start() {
    controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
  }

  func requireIdle() throws {
    try require(
      !isBusy,
      t("請等映像處理或 USB 寫入完成後再更新。", "Wait until image preparation or USB writing finishes before updating.")
    )
  }

  @objc
  func checkForUpdates(_ sender: Any?) {
    guard !isBusy, controller?.updater.canCheckForUpdates == true else { return }
    controller?.checkForUpdates(sender)
  }

  @objc
  func toggleAutomaticChecks(_ sender: NSMenuItem) {
    guard !isBusy, let updater = controller?.updater else { return }
    updater.automaticallyChecksForUpdates.toggle()
    sender.state = updater.automaticallyChecksForUpdates ? .on : .off
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    guard let updater = controller?.updater else { return false }
    if menuItem.action == #selector(toggleAutomaticChecks(_:)) {
      menuItem.state = updater.automaticallyChecksForUpdates ? .on : .off
      return !isBusy
    }
    return !isBusy && updater.canCheckForUpdates
  }

  func updater(_: SPUUpdater, mayPerform _: SPUUpdateCheck) throws {
    try requireIdle()
  }

  func postponeInstallation(_ install: @escaping () -> Void) -> Bool {
    guard isBusy else { return false }
    pendingInstallation = install
    return true
  }

  func updater(
    _: SPUUpdater,
    shouldPostponeRelaunchForUpdate _: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    postponeInstallation(installHandler)
  }
}
