#if SPARKLE_UPDATES
import AppKit
import Sparkle

/// Only signed distribution bundles are configured for the official update channel.
@MainActor
final class ApplicationUpdates: NSObject, @preconcurrency SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    private weak var statusButton: NSStatusBarButton?
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    private var pendingVersion: String? {
        didSet {
            statusButton?.title = pendingVersion == nil ? "" : " •"
            statusButton?.imagePosition = pendingVersion == nil ? .imageOnly : .imageLeading
        }
    }

    init?(statusButton: NSStatusBarButton?) {
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return nil }
        self.statusButton = statusButton
        super.init()
        controller.startUpdater()
    }

    // The status menu is rebuilt on open with autoenablesItems disabled.
    func addItems(to menu: NSMenu) {
        let title = pendingVersion.map { L10n.text("更新到 %1$@…", $0) } ?? L10n.text("检查更新…")
        let check = NSMenuItem(title: title, action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        check.target = controller
        check.isEnabled = controller.updater.canCheckForUpdates
        menu.addItem(check)
        let automatic = NSMenuItem(title: L10n.text("自动检查更新"), action: #selector(toggleChecks), keyEquivalent: "")
        automatic.target = self
        automatic.state = controller.updater.automaticallyChecksForUpdates ? .on : .off
        menu.addItem(automatic)
    }

    @objc private func toggleChecks() {
        controller.updater.automaticallyChecksForUpdates.toggle()
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        guard L10n.language == "zh-Hans" else { return nil }
        return Bundle.main.object(forInfoDictionaryKey: "LessFinderChineseFeedURL") as? String
    }

    // A status item has no Dock icon. Defer a scheduled prompt until the user selects it.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { pendingVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { pendingVersion = nil }
    func standardUserDriverWillFinishUpdateSession() { pendingVersion = nil }
}
#endif
