import AppKit
import Combine
import Sparkle

/// Updates only the installed input-method bundle; dictionaries live outside it.
@MainActor
public final class UpdateController: NSObject, ObservableObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    public static let shared = UpdateController()
    public static let checkInterval: TimeInterval = 6 * 60 * 60
    public static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.10.0" }
    public enum State { case notChecked, checking, current, available, failed }
    private var controller: SPUStandardUpdaterController?
    private var cancellables = Set<AnyCancellable>()
    @Published public private(set) var canCheckForUpdates = false
    @Published public private(set) var state: State = .notChecked
    @Published public private(set) var availableVersion: String?
    @Published public private(set) var lastCheckedAt: Date?
    @Published public private(set) var nextCheckAt: Date?
    @Published public private(set) var lastErrorMessage: String?
    @Published public var automaticallyChecksForUpdates = true {
        didSet {
            controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            if !automaticallyChecksForUpdates { nextCheckAt = nil }
        }
    }

    private var reminder: NSStatusItem?
    public var supportsGentleScheduledUpdateReminders: Bool { true }

    public func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !state.userInitiated, reminder == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "AetherKey 有可用更新")
        item.button?.toolTip = "查看 AetherKey \(update.displayVersionString) 更新"
        item.button?.target = self
        item.button?.action = #selector(showScheduledUpdate)
        reminder = item
    }

    @objc private func showScheduledUpdate() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    public func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        removeReminder()
    }

    public func standardUserDriverWillFinishUpdateSession() {
        removeReminder()
    }

    private func removeReminder() {
        if let reminder { NSStatusBar.system.removeStatusItem(reminder) }
        reminder = nil
    }

    public func start() {
        guard controller == nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        controller.updater.updateCheckInterval = Self.checkInterval
        canCheckForUpdates = controller.updater.canCheckForUpdates
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        lastCheckedAt = controller.updater.lastUpdateCheckDate
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &cancellables)
        controller.updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.lastCheckedAt = $0 }
            .store(in: &cancellables)
    }

    @objc public func checkForUpdates() {
        start()
        canCheckForUpdates = controller?.updater.canCheckForUpdates ?? canCheckForUpdates
        guard canCheckForUpdates else {
            lastErrorMessage = "当前正在执行更新会话，请稍后再试。"
            return
        }
        lastErrorMessage = nil
        state = .checking
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    public func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableVersion = item.displayVersionString
        lastErrorMessage = nil
        state = .available
    }

    public func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
        lastErrorMessage = nil
        state = .current
    }

    public func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        nextCheckAt = Date().addingTimeInterval(delay)
    }

    public func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard let error else { return }
        let nsError = error as NSError
        // Ignore expected "already up to date" or user-dismissed update prompts.
        if nsError.domain == SUSparkleErrorDomain && nsError.code == Int(SUError.noUpdateError.rawValue) {
            return
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            if state == .checking { state = availableVersion != nil ? .available : .current }
            return
        }
        if state != .available {
            state = .failed
            lastErrorMessage = error.localizedDescription
        }
    }
}
