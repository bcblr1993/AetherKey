import AppKit
import Carbon
import os
import Combine

/// Publish readiness without making IMK wait on a lexicon initializer.
enum EngineWarmup {
    private static let state = OSAllocatedUnfairLock<DispatchGroup?>(initialState: nil)
    static var pending: DispatchGroup? { state.withLock { $0 } }

    static func start() {
        let group = DispatchGroup()
        group.enter()
        state.withLock { $0 = group }
        let shouldWarmWubi = AetherSettings.shared.snapshot.pinyinScheme == .wubi86
        DispatchQueue.global(qos: .userInitiated).async {
            PinyinEngine.shared.preload()
            if shouldWarmWubi {
                WubiEngine.preloadSharedInBackground()
            }
            _ = QuickSnippetStore.shared
            _ = EmojiLexicon.primaryMatches(for: "nihao")
            state.withLock { $0 = nil }
            group.leave()
        }
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var cancellables = Set<AnyCancellable>()
    private var autoSyncTimer: DispatchSourceTimer?

    /// Removes legacy standalone `NSStatusItem` defaults left over from pre-2.0.4 builds
    /// so macOS merges AetherKey exclusively into the system Input Menu dropdown.
    public static func clearLegacyStatusItemDefaults(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "NSStatusItem VisibleCC Item-0")
        defaults.removeObject(forKey: "NSStatusItem Preferred Position Item-0")
        defaults.removeObject(forKey: "NSStatusItem Visible Item-0")
        defaults.removeObject(forKey: "aetherkey.settings.alwaysShowMenuBarIcon")
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Self.clearLegacyStatusItemDefaults()

        invalidateIntlFileCacheModificationPasteboard()
        LoginItemController.shared.start()
        UpdateController.shared.start()
        setupClipboardMonitoring()
        setupSystemSessionAndDisplayObservers()
        setupAutoSyncLifecycle()
        setupSchemeWarmupObserver()
        let url = Bundle.main.bundleURL
        Task {
            let refreshed = await Task.detached(priority: .utility) {
                guard InputMethodRegistrar.isInstalledInputMethodPath(url),
                      let fingerprint = InputMethodRegistrar.bundleFingerprint(at: url),
                      InputMethodRegistrar.shouldRefreshForBundleChange(
                        currentFingerprint: fingerprint,
                        lastRecordedFingerprint: InputMethodRegistrar.lastRecordedFingerprint()
                      ) else { return false }
                InputMethodRegistrar.registerWithLaunchServices(bundleURL: url)
                InputMethodRegistrar.recordRegisteredFingerprint(fingerprint)
                return true
            }.value
            if refreshed {
                _ = await InputMethodRegistrar.registerAndCycleEnable(
                    bundleURL: url, forceCycleEnable: false, selectAfterEnable: false
                )
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        autoSyncTimer?.cancel()
        autoSyncTimer = nil
        UserLexicon.shared.flushPendingWrites()
        QuickSnippetStore.shared.flushPendingWrites()
        ClipboardHistoryStore.shared.flushPendingWrites()
    }

    private func setupAutoSyncLifecycle() {
        let scheduleOrCancel: (Bool) -> Void = { [weak self] enabled in
            guard let self else { return }
            self.autoSyncTimer?.cancel()
            self.autoSyncTimer = nil
            guard enabled else { return }
            DispatchQueue.global(qos: .utility).async {
                _ = try? LexiconSyncManager.shared.syncNow()
            }
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 1800, repeating: 1800, leeway: .seconds(60))
            timer.setEventHandler {
                guard AetherSettings.shared.snapshot.isAutoSyncEnabled else { return }
                _ = try? LexiconSyncManager.shared.syncNow()
            }
            self.autoSyncTimer = timer
            timer.resume()
        }

        scheduleOrCancel(AetherSettings.shared.isAutoSyncEnabled)
        AetherSettings.shared.$isAutoSyncEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { enabled in
                scheduleOrCancel(enabled)
            }
            .store(in: &cancellables)
    }

    private func setupSchemeWarmupObserver() {
        AetherSettings.shared.$pinyinScheme
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { scheme in
                if scheme == .wubi86 {
                    WubiEngine.preloadSharedInBackground()
                }
            }
            .store(in: &cancellables)
    }

    private func setupSystemSessionAndDisplayObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wsNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        for name in wsNames {
            wsCenter.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { _ in
                    AetherInputController.handleSystemSessionOrDisplayChange()
                }
                .store(in: &cancellables)
        }
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                AetherInputController.handleSystemSessionOrDisplayChange()
            }
            .store(in: &cancellables)
    }

    /// Clears CarbonCore's in-memory `AppleIntlFileCacheModificationDatePasteboard` so sandboxed
    /// extensions like `KeyboardSettings.appex` immediately detect `~/Library/Input Methods/AetherKey.app`.
    private func invalidateIntlFileCacheModificationPasteboard() {
        InputMethodRegistrar.invalidateIntlFileCache()
        TISRegisterInputSource(Bundle.main.bundleURL as CFURL)
    }

    private func setupClipboardMonitoring() {
        if AetherSettings.shared.isClipboardHistoryEnabled {
            ClipboardHistoryStore.shared.startMonitoring()
        }
        AetherSettings.shared.$isClipboardHistoryEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { enabled in
                if enabled {
                    ClipboardHistoryStore.shared.startMonitoring()
                } else {
                    ClipboardHistoryStore.shared.stopMonitoring()
                }
            }
            .store(in: &cancellables)
    }
}
