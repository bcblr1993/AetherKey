import AppKit
import ApplicationServices
import Carbon
import InputMethodKit
import OSLog

/// Global shared candidate panel instance
@MainActor
public enum CandidatePanelHolder {
    private static var _shared: CandidatePanel?

    public static var shared: CandidatePanel {
        if let existing = _shared { return existing }
        let panel = CandidatePanel()
        _shared = panel
        return panel
    }

    public static func dismissIfCreated() {
        _shared?.dismiss()
    }

    public static func resetAnchorIfCreated() {
        _shared?.resetAnchor()
    }
}

/// AetherKey Input Controller conforming to macOS IMKServer specifications.
/// Designed for Apple Silicon with zero-blocking synchronous event handling,
/// DP sentence composition, partial prefix commit, Pangu spacing, smart punctuation,
/// Shift toggle, and AetherNative Liquid Glass visual aesthetics.
@objc(AetherInputController)
public final class AetherInputController: IMKInputController, @unchecked Sendable {
    private static let lifecycleLog = Logger(subsystem: "com.aethernative.inputmethod.AetherKey", category: "IMKLifecycle")

    // MARK: - State Management
    @MainActor public private(set) static weak var currentActive: AetherInputController?
    private static let syntheticEventTag: Int64 = 0x41455448

    private var compositionScheme: PinyinScheme = .full
    private var isCalculatorComposition: Bool {
        compositionScheme != .wubi86 && buffer.hasPrefix("v") && (compositionScheme == .full || buffer.dropFirst().first?.isNumber == true)
    }
    private var isUModeComposition: Bool {
        compositionScheme == .full && buffer.hasPrefix("u") && buffer.count > 1
    }
    private var buffer: String = ""
    private var rawBuffer: String = ""
    private var compositionCursor: Int = 0
    private var originalFullBuffer: String = ""
    private var partialComposedText: String = ""
    private var inputMode: InputMode = .chinese
    private var allCandidates: [Candidate] = []
    private var candidateViewMode: CandidateViewMode = AetherSettings.shared.defaultViewMode
    private var currentPage: Int = 1
    private var pageSize: Int {
        let base = AetherSettings.shared.candidatePageSize
        if AetherSettings.shared.candidateLayoutOrientation == .vertical { return base }
        return candidateViewMode == .scroll ? base * 2 : base
    }
    private var selectedIndexInPage: Int = 0
    private weak var activeClient: AnyObject? = nil
    private weak var cachedClientRef: AnyObject? = nil
    private var cachedClientBundleID: String? = nil
    private var cachedClientUniqueID: String? = nil
    private var cachedClientMetadataValid: Bool = false
    private var cachedCompositionWindowLevel: CGWindowLevel? = nil
    private var menuTargetBundleIdentifier: String? = nil

    // Tracking context, Shift single-tap, Caps Lock & auto-paired punctuation
    private var shiftPressTime: TimeInterval = 0
    private var shiftSoleModifier: Bool = false
    private var shiftDisqualifiedUntilAllReleased: Bool = false
    private var shiftPressKeyCode: UInt16 = 0
    private var lastCapsLockOn: Bool = false
    private var lastCommittedChar: Character? = nil
    private var compositionPrecedingChar: Character? = nil
    private var lastLearnedCommits: [(pinyin: String, word: String)] = []
    private var lastCommittedWordForBigram: String? = nil
    private var lastLearnedBigram: (prev: String, next: String)? = nil
    private var lastCommitWasSmartPunctuation: Bool = false
    private var lastAutoPairedCloseChar: Character? = nil
    private var activeAutoPairCloseChar: Character? = nil
    private var lastSecureInputLogTime: TimeInterval = 0
    private var compositionContext = ""
    private var committedContext = ""
    private var committedContextEnd: Int?
    private var lastCompositionCaretRect: NSRect?
    private var compositionGeneration: Int = 0
    private var pendingGeneration: Int?
    var pendingWarmup: @Sendable () -> DispatchGroup? = { EngineWarmup.pending }
    private let punctuation = SmartPunctuation()

    internal var caretBacktrackHandler: (() -> Bool)? = nil
    internal var caretAdvanceHandler: (() -> Bool)? = nil
    internal var forwardDeleteHandler: (() -> Bool)? = nil
    internal var frontmostBundleIdentifierProvider: (() -> String?)? = nil
    internal var isSecureEventInputProvider: () -> Bool = { IsSecureEventInputEnabled() }

    private static let manualModeLock = NSLock()
    nonisolated(unsafe) private static var manualModeOverrides: [String: InputMode] = [:]

    /// Resets transient display anchors, modifier latch state, and cached client metadata
    /// after sleep/wake, remote unlock, Fast User Switching, or virtual monitor changes.
    @MainActor
    public static func handleSystemSessionOrDisplayChange() {
        CandidatePanelHolder.resetAnchorIfCreated()
        guard let active = currentActive else { return }
        active.invalidateClientMetadataCache()
        active.lastCompositionCaretRect = nil
        active.shiftPressTime = 0
        active.shiftSoleModifier = false
        active.shiftDisqualifiedUntilAllReleased = false
        active.shiftPressKeyCode = 0
        active.lastCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        lifecycleLog.debug("systemSessionOrDisplayChange reset transient state")
    }

    // MARK: - IMK Lifecycle
    public override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: server == nil ? nil : inputClient)
        self.activeClient = inputClient as AnyObject?
    }

    public override func activateServer(_ sender: Any!) {
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let microseconds = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            Self.lifecycleLog.debug("activateServer elapsed_us=\(microseconds, privacy: .public)")
        }
        super.activateServer(sender)
        let clientChanged = activeClient !== (sender as AnyObject?)
        self.activeClient = sender as AnyObject?
        invalidateClientMetadataCache()
        onMainActor { Self.currentActive = self }
        if clientChanged && !buffer.isEmpty {
            clearState()
        }
        shiftPressTime = 0
        shiftSoleModifier = false
        shiftDisqualifiedUntilAllReleased = false
        shiftPressKeyCode = 0
        lastCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        lastAutoPairedCloseChar = nil
        activeAutoPairCloseChar = nil
        lastCommittedWordForBigram = nil
        lastLearnedBigram = nil
        if let overridden = savedManualMode(for: sender) {
            inputMode = overridden
        } else {
            let bundleId = effectiveBundleIdentifier(from: sender)
            inputMode = ContextDetector.shared.resolvedDefaultMode(for: bundleId, settings: AetherSettings.shared)
        }
    }

    public override func deactivateServer(_ sender: Any!) {
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let microseconds = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            Self.lifecycleLog.debug("deactivateServer elapsed_us=\(microseconds, privacy: .public)")
        }
        shiftPressTime = 0
        shiftSoleModifier = false
        shiftDisqualifiedUntilAllReleased = false
        shiftPressKeyCode = 0
        committedContext = ""
        committedContextEnd = nil
        lastCommittedChar = nil
        compositionPrecedingChar = nil
        lastLearnedCommits.removeAll()
        lastCommittedWordForBigram = nil
        lastLearnedBigram = nil
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        activeAutoPairCloseChar = nil
        cachedCompositionWindowLevel = nil
        punctuation.resetState()
        onMainActor { [weak self] in
            guard let self else { return }
            let isCurrentOrNone = (Self.currentActive === self || Self.currentActive == nil)
            if Self.currentActive === self {
                Self.currentActive = nil
            }
            if isCurrentOrNone {
                ToolboxPanelHolder.dismissIfCreated()
            }
        }
        if !buffer.isEmpty {
            resetComposition(client: sender)
        } else if inputMode == .vMode || inputMode == .uMode {
            inputMode = .chinese
        }
        super.deactivateServer(sender)
    }

    public override func commitComposition(_ sender: Any!) {
        var iterations = 0
        while !buffer.isEmpty && iterations < 32 {
            iterations += 1
            let prevCount = buffer.count
            commitCurrentSelection(client: sender)
            if !buffer.isEmpty && buffer.count >= prevCount {
                commitRaw(client: sender)
                break
            }
        }
        if !buffer.isEmpty {
            commitRaw(client: sender)
        }
    }

    public override func menu() -> NSMenu! {
        let menu = NSMenu(title: "AetherKey")
        let settings = AetherSettings.shared

        let dictionaryTitle: String
        if pendingWarmup() != nil {
            dictionaryTitle = "词库加载中…"
        } else {
            let count = settings.pinyinScheme == .wubi86
                ? "五笔 86 · \(WubiEngine.shared.entryCount.formatted()) 条编码"
                : "\(PinyinLexicon.entryCount.formatted()) 条拼音词库"
            dictionaryTitle = "\(count) (已习得 \(UserLexicon.shared.learnedEntryCount) 词)"
        }
        let statsItem = NSMenuItem(
            title: "AetherKey \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.3.0") · \(dictionaryTitle)",
            action: nil,
            keyEquivalent: ""
        )
        statsItem.isEnabled = false
        menu.addItem(statsItem)

        menu.addItem(NSMenuItem.separator())

        let modeTitle: String
        switch inputMode {
        case .chinese:
            modeTitle = "当前模式：中文 (单击 Shift 切换)"
        case .english:
            modeTitle = "当前模式：英文 EN (单击 Shift 切换)"
        case .vMode:
            modeTitle = "当前模式：v 宏模式 (单击 Shift 切换)"
        case .uMode:
            modeTitle = "当前模式：u 拆字模式 (单击 Shift 切换)"
        }
        let modeItem = NSMenuItem(title: modeTitle, action: #selector(menuToggleInputMode), keyEquivalent: "")
        modeItem.target = self
        menu.addItem(modeItem)

        let toolboxItem = NSMenuItem(title: "快捷工具箱（常用语 / 剪贴板 / 符号）…", action: #selector(menuOpenToolbox), keyEquivalent: "")
        toolboxItem.target = self
        menu.addItem(toolboxItem)

        if let bundleId = currentClientBundleIdentifier(from: activeClient) {
            menuTargetBundleIdentifier = bundleId
            let currentRule = settings.appDefaultMode(for: bundleId)
            let ruleLabel = currentRule?.title ?? "跟随全局"
            let appRuleRootItem = NSMenuItem(title: "此应用默认模式：\(ruleLabel)", action: nil, keyEquivalent: "")
            let appRuleSubmenu = NSMenu(title: "此应用默认模式")

            let globalItem = NSMenuItem(title: "跟随全局", action: #selector(menuSetAppDefaultGlobal), keyEquivalent: "")
            globalItem.target = self
            globalItem.state = currentRule == nil ? .on : .off
            appRuleSubmenu.addItem(globalItem)

            let englishItem = NSMenuItem(title: "默认英文", action: #selector(menuSetAppDefaultEnglish), keyEquivalent: "")
            englishItem.target = self
            englishItem.state = currentRule == .english ? .on : .off
            appRuleSubmenu.addItem(englishItem)

            let chineseItem = NSMenuItem(title: "默认中文", action: #selector(menuSetAppDefaultChinese), keyEquivalent: "")
            chineseItem.target = self
            chineseItem.state = currentRule == .chinese ? .on : .off
            appRuleSubmenu.addItem(chineseItem)

            appRuleRootItem.submenu = appRuleSubmenu
            menu.addItem(appRuleRootItem)
        } else {
            menuTargetBundleIdentifier = nil
        }

        let schemeRootItem = NSMenuItem(title: "输入方案：\(settings.pinyinScheme.title)", action: nil, keyEquivalent: "")
        let schemeSubmenu = NSMenu(title: "输入方案")
        for scheme in PinyinScheme.allCases {
            let action: Selector
            switch scheme {
            case .full: action = #selector(menuSelectFull)
            case .flypy: action = #selector(menuSelectFlypy)
            case .microsoft: action = #selector(menuSelectMicrosoft)
            case .zrm: action = #selector(menuSelectZrm)
            case .sogou: action = #selector(menuSelectSogou)
            case .wubi86: action = #selector(menuSelectWubi86)
            }
            let item = NSMenuItem(title: scheme.title, action: action, keyEquivalent: "")
            item.target = self
            item.state = settings.pinyinScheme == scheme ? .on : .off
            schemeSubmenu.addItem(item)
        }
        schemeRootItem.submenu = schemeSubmenu
        menu.addItem(schemeRootItem)

        let viewTitle = (candidateViewMode == .scroll) ? "候选视图：卷轴模式 (⌥Tab 切换)" : "候选视图：翻页模式 (⌥Tab 切换)"
        let viewItem = NSMenuItem(title: viewTitle, action: #selector(menuToggleViewMode), keyEquivalent: "")
        viewItem.target = self
        menu.addItem(viewItem)

        let orientationItem = NSMenuItem(title: "候选竖排布局", action: #selector(menuToggleLayoutOrientation), keyEquivalent: "")
        orientationItem.target = self
        orientationItem.state = settings.candidateLayoutOrientation == .vertical ? .on : .off
        menu.addItem(orientationItem)

        menu.addItem(NSMenuItem.separator())

        let traditionalItem = NSMenuItem(title: "输出繁体中文", action: #selector(menuToggleTraditional), keyEquivalent: "f")
        traditionalItem.keyEquivalentModifierMask = [.control, .shift]
        traditionalItem.target = self
        traditionalItem.state = settings.isTraditionalChineseEnabled ? .on : .off
        menu.addItem(traditionalItem)

        let panguItem = NSMenuItem(title: "盘古之白自动空格", action: #selector(menuTogglePangu), keyEquivalent: "")
        panguItem.target = self
        panguItem.state = settings.isPanguSpacingEnabled ? .on : .off
        menu.addItem(panguItem)

        let punctItem = NSMenuItem(title: "智能中文标点与配对引号", action: #selector(menuTogglePunctuation), keyEquivalent: "")
        punctItem.target = self
        punctItem.state = settings.isSmartPunctuationEnabled ? .on : .off
        menu.addItem(punctItem)

        let englishPunctItem = NSMenuItem(title: "中文使用英文标点", action: #selector(menuToggleEnglishPunctuation), keyEquivalent: ".")
        englishPunctItem.keyEquivalentModifierMask = [.control]
        englishPunctItem.target = self
        englishPunctItem.state = settings.isEnglishPunctuationEnabled ? .on : .off
        menu.addItem(englishPunctItem)

        let fuzzyItem = NSMenuItem(title: "模糊音智能纠错", action: #selector(menuToggleFuzzy), keyEquivalent: "")
        fuzzyItem.target = self
        fuzzyItem.isEnabled = settings.pinyinScheme != .wubi86
        fuzzyItem.state = settings.isFuzzyPinyinEnabled ? .on : .off
        menu.addItem(fuzzyItem)

        let termItem = NSMenuItem(title: "终端与 IDE 自动英文模式", action: #selector(menuToggleTerminalAutoEnglish), keyEquivalent: "")
        termItem.target = self
        termItem.state = settings.isAutoEnglishInTerminalEnabled ? .on : .off
        menu.addItem(termItem)

        menu.addItem(NSMenuItem.separator())

        let prefsItem = NSMenuItem(title: "AetherKey 偏好设置与词库中心...", action: #selector(menuOpenPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        let syncItem = NSMenuItem(title: "立即同步词库与常用语", action: #selector(menuSyncLexiconNow), keyEquivalent: "")
        syncItem.target = self
        menu.addItem(syncItem)

        let refreshMenuItem = NSMenuItem(title: "刷新系统输入法菜单", action: #selector(menuRefreshSystemInputMenu), keyEquivalent: "")
        refreshMenuItem.target = self
        menu.addItem(refreshMenuItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(menuCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        return menu
    }

    @objc private func menuSelectWubi86() { selectScheme(.wubi86) }

    @objc private func menuSelectFull() { selectScheme(.full) }
    @objc private func menuSelectFlypy() { selectScheme(.flypy) }
    @objc private func menuSelectMicrosoft() { selectScheme(.microsoft) }
    @objc private func menuSelectZrm() { selectScheme(.zrm) }
    @objc private func menuSelectSogou() { selectScheme(.sogou) }

    private func selectScheme(_ scheme: PinyinScheme) {
        // Existing marked text keeps its original layout until committed or cancelled.
        AetherSettings.shared.pinyinScheme = scheme
    }

    @objc private func menuCheckForUpdates() {
        MainActor.assumeIsolated { UpdateController.shared.checkForUpdates() }
    }

    @objc private func menuToggleInputMode() {
        toggleInputMode(client: activeClient, showHUD: true)
    }

    @objc private func menuToggleViewMode() {
        toggleViewMode(client: activeClient)
    }

    @objc private func menuToggleLayoutOrientation() {
        let current = AetherSettings.shared.candidateLayoutOrientation
        AetherSettings.shared.candidateLayoutOrientation = (current == .vertical ? .horizontal : .vertical)
        if !buffer.isEmpty {
            currentPage = 1
            selectedIndexInPage = 0
            renderPanel(client: activeClient)
        }
    }

    @objc private func menuToggleTraditional() {
        AetherSettings.shared.isTraditionalChineseEnabled.toggle()
        showScriptHUD(client: activeClient)
        if !buffer.isEmpty {
            updateCandidates(client: activeClient)
        }
    }

    @objc private func menuSetAppDefaultGlobal() {
        applyAppDefaultMode(nil)
    }

    @objc private func menuSetAppDefaultEnglish() {
        applyAppDefaultMode(.english)
    }

    @objc private func menuSetAppDefaultChinese() {
        applyAppDefaultMode(.chinese)
    }

    private func invalidateClientMetadataCache() {
        cachedClientRef = nil
        cachedClientBundleID = nil
        cachedClientUniqueID = nil
        cachedClientMetadataValid = false
        cachedCompositionWindowLevel = nil
    }

    private func cachedMetadata(for client: Any?) -> (bundleID: String?, uniqueID: String?) {
        guard let obj = client as AnyObject?, let textInput = client as? IMKTextInput else {
            return (nil, nil)
        }
        if cachedClientMetadataValid, cachedClientRef === obj {
            return (cachedClientBundleID, cachedClientUniqueID)
        }
        let bundle = textInput.bundleIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBundle = (bundle?.isEmpty == false) ? bundle : nil
        let unique: String?
        if normalizedBundle == nil {
            let rawUnique = textInput.uniqueClientIdentifierString()?.trimmingCharacters(in: .whitespacesAndNewlines)
            unique = (rawUnique?.isEmpty == false) ? rawUnique : nil
        } else {
            unique = nil
        }
        cachedClientRef = obj
        cachedClientBundleID = normalizedBundle
        cachedClientUniqueID = unique
        // Only lock the cache when at least one identifier was resolved; remote/waking hosts
        // can briefly return nil before their IMK client session finishes initializing.
        cachedClientMetadataValid = (normalizedBundle != nil || unique != nil)
        return (normalizedBundle, unique)
    }

    private func currentClientBundleIdentifier(from client: Any?) -> String? {
        cachedMetadata(for: client).bundleID
    }

    private func applyAppDefaultMode(_ mode: AppDefaultInputMode?) {
        let targetClient = resolveClient(activeClient)
        guard let bundleId = currentClientBundleIdentifier(from: targetClient) ?? menuTargetBundleIdentifier else { return }
        AetherSettings.shared.setAppDefaultMode(mode, for: bundleId)
        Self.clearManualMode(for: targetClient, bundleIdentifier: bundleId)

        let resolved = ContextDetector.shared.resolvedDefaultMode(for: bundleId, settings: AetherSettings.shared)
        if inputMode != resolved {
            if !buffer.isEmpty && (resolved == .english || inputMode == .vMode || inputMode == .uMode) {
                commitRaw(client: targetClient)
            }
            inputMode = resolved
        }
    }

    @objc private func menuTogglePangu() {
        AetherSettings.shared.isPanguSpacingEnabled.toggle()
    }

    @objc private func menuTogglePunctuation() {
        AetherSettings.shared.isSmartPunctuationEnabled.toggle()
    }

    @objc private func menuToggleEnglishPunctuation() {
        AetherSettings.shared.isEnglishPunctuationEnabled.toggle()
        showPunctuationHUD(client: activeClient)
    }

    @objc private func menuToggleFuzzy() {
        AetherSettings.shared.isFuzzyPinyinEnabled.toggle()
    }

    @objc private func menuToggleTerminalAutoEnglish() {
        AetherSettings.shared.isAutoEnglishInTerminalEnabled.toggle()
    }

    @objc private func menuOpenPreferences() {
        Task { @MainActor in
            PreferencesWindowController.shared.showWindow()
        }
    }

    @objc private func menuSyncLexiconNow() {
        DispatchQueue.global(qos: .utility).async {
            do {
                _ = try LexiconSyncManager.shared.syncNow()
                Task { @MainActor in
                    StatusHUDHolder.shared.show(badge: "同步", title: "词库与常用语已同步", isAccent: true, anchorRect: nil)
                }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    StatusHUDHolder.shared.show(badge: "失败", title: message, isAccent: false, anchorRect: nil)
                }
            }
        }
    }

    @objc private func menuRefreshSystemInputMenu() {
        Task { @MainActor in
            let ok = await InputMethodRegistrar.refreshSystemAndReenable(
                bundleURL: Bundle.main.bundleURL,
                selectAfterRefresh: true
            )
            StatusHUDHolder.shared.show(
                badge: ok ? "刷新" : "提醒",
                title: ok ? "系统输入法菜单已刷新" : "已刷新，请在键盘设置确认输入法",
                isAccent: ok,
                anchorRect: nil
            )
        }
    }

    @objc private func menuOpenToolbox() {
        openToolbox(tab: nil, client: activeClient)
    }

    public override func hidePalettes() {
        onMainActor {
            CandidatePanelHolder.dismissIfCreated()
            ToolboxPanelHolder.dismissIfCreated()
        }
        super.hidePalettes()
    }

    public override func recognizedEvents(_ sender: Any!) -> Int {
        return Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    // MARK: - Remote Desktop / Synthetic Key Normalization
    private static let ansiKeyCodeToCharacter: [UInt16: (normal: String, shifted: String)] = [
        0: ("a", "A"), 1: ("s", "S"), 2: ("d", "D"), 3: ("f", "F"),
        4: ("h", "H"), 5: ("g", "G"), 6: ("z", "Z"), 7: ("x", "X"),
        8: ("c", "C"), 9: ("v", "V"), 11: ("b", "B"), 12: ("q", "Q"),
        13: ("w", "W"), 14: ("e", "E"), 15: ("r", "R"), 16: ("y", "Y"),
        17: ("t", "T"), 18: ("1", "!"), 19: ("2", "@"), 20: ("3", "#"),
        21: ("4", "$"), 22: ("6", "^"), 23: ("5", "%"), 24: ("=", "+"),
        25: ("9", "("), 26: ("7", "&"), 27: ("-", "_"), 28: ("8", "*"),
        29: ("0", ")"), 30: ("]", "}"), 31: ("o", "O"), 32: ("u", "U"),
        33: ("[", "{"), 34: ("i", "I"), 35: ("p", "P"), 36: ("\r", "\r"),
        37: ("l", "L"), 38: ("j", "J"), 39: ("'", "\""), 40: ("k", "K"),
        41: (";", ":"), 42: ("\\", "|"), 43: (",", "<"), 44: ("/", "?"),
        45: ("n", "N"), 46: ("m", "M"), 47: (".", ">"), 48: ("\t", "\u{19}"),
        49: (" ", " "), 50: ("`", "~"), 51: ("\u{7F}", "\u{7F}"), 53: ("\u{1B}", "\u{1B}"),
        65: (".", "."), 67: ("*", "*"), 69: ("+", "+"), 75: ("/", "/"),
        76: ("\r", "\r"), 78: ("-", "-"), 81: ("=", "="),
        82: ("0", "0"), 83: ("1", "1"), 84: ("2", "2"), 85: ("3", "3"),
        86: ("4", "4"), 87: ("5", "5"), 88: ("6", "6"), 89: ("7", "7"),
        91: ("8", "8"), 92: ("9", "9")
    ]

    private static let shiftPunctuationMap: [Character: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%",
        "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|",
        ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?", "`": "~"
    ]

    private static func effectiveCharacters(for event: NSEvent) -> String? {
        if let chars = event.characters, !chars.isEmpty {
            return chars
        }
        let flags = event.modifierFlags
        guard flags.intersection([.command, .control, .option]).isEmpty else {
            return nil
        }
        let isShift = flags.contains(.shift)
        let isCaps = flags.contains(.capsLock)
        if let base = event.charactersIgnoringModifiers, !base.isEmpty {
            if base.count == 1, let ch = base.first, ch.isASCII {
                if ch.isLetter {
                    let uppercase = (isShift != isCaps)
                    return uppercase ? String(ch).uppercased() : String(ch).lowercased()
                }
                if isShift, let shifted = shiftPunctuationMap[ch] {
                    return shifted
                }
            }
            return base
        }
        if let mapped = ansiKeyCodeToCharacter[event.keyCode] {
            if mapped.normal.count == 1, let ch = mapped.normal.first, ch.isASCII && ch.isLetter {
                let uppercase = (isShift != isCaps)
                return uppercase ? mapped.shifted : mapped.normal
            }
            return isShift ? mapped.shifted : mapped.normal
        }
        return nil
    }

    private static func effectiveKeyCode(for event: NSEvent, characters: String?) -> UInt16 {
        if let chars = characters, !chars.isEmpty {
            if chars == " " { return 49 }
            if chars == "\r" || chars == "\n" || chars == "\u{03}" { return 36 }
            if chars == "\u{7F}" || chars == "\u{08}" { return 51 }
            if chars == "\u{1B}" { return 53 }
            if chars == "\t" || chars == "\u{19}" { return 48 }
            if chars.unicodeScalars.count == 1, let scalar = chars.unicodeScalars.first {
                switch scalar.value {
                case 0xF700: return 126 // Up
                case 0xF701: return 125 // Down
                case 0xF702: return 123 // Left
                case 0xF703: return 124 // Right
                case 0xF728: return 117 // Forward Delete
                case 0xF729: return 115 // Home
                case 0xF72B: return 119 // End
                case 0xF72C: return 116 // Page Up
                case 0xF72D: return 121 // Page Down
                default: break
                }
            }
        }
        if event.keyCode == 0 {
            if let chars = characters, chars.count == 1, let ch = chars.first {
                switch ch {
                case "-": return 27
                case "=": return 24
                case ",": return 43
                case ".": return 47
                case ";": return 41
                case "[": return 33
                case "]": return 30
                default: break
                }
            }
            let flags = event.modifierFlags
            if flags.contains(.control) || flags.contains(.option),
               let base = event.charactersIgnoringModifiers?.lowercased() {
                switch base {
                case ".": return 47
                case "f": return 3
                case "v": return 9
                case "e": return 14
                case "p": return 35
                case "u": return 32
                default: break
                }
            }
        }
        return event.keyCode
    }

    private static let numpadKeyCodes: Set<UInt16> = [65, 67, 69, 75, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
    private static let numpadOperatorKeyCodes: Set<UInt16> = [65, 67, 69, 75, 78, 81]

    private static func isPrivateUseFunctionKey(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return !scalars.isEmpty && scalars.allSatisfy { (0xF700...0xF8FF).contains($0.value) }
    }

    private static func isValidSelectionRange(_ selection: NSRange) -> Bool {
        selection.location != NSNotFound
            && selection.location >= 0
            && selection.location < 10_000_000
            && selection.length >= 0
    }

    // MARK: - Synchronous Event Interception
    public override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event else { return false }
        self.activeClient = sender as AnyObject?
        onMainActor { Self.currentActive = self }

        synchronizeManualMode(client: sender)

        // 1. Shift / Caps Lock tap detection for instantaneous Chinese / English toggle
        if event.type == .flagsChanged {
            handleFlagsChanged(event: event, client: sender)
            return false // Allow OS to receive flag changes
        }

        // Only intercept keyDown events
        guard event.type == .keyDown else {
            return false
        }

        // Do not clear auto-paired state or intercept synthetic cursor-backtrack / forward-delete events
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return false
        }

        // Never intercept or learn while Secure Event Input (password fields, auth prompts) is active.
        if isSecureEventInputProvider() {
            let now = CACurrentMediaTime()
            if now - lastSecureInputLogTime >= 5.0 {
                lastSecureInputLogTime = now
                Self.lifecycleLog.notice("secureEventInput active; passing key event through")
            }
            if !buffer.isEmpty {
                resetComposition(client: sender)
            }
            return false
        }

        // Shift or other key held while keyDown pressed -> disqualify pending Shift single-tap.
        // If Shift is no longer held (e.g. a remote Shift+key dropped its trailing flagsChanged),
        // clear the sticky lockout so subsequent Shift taps continue working.
        if event.modifierFlags.contains(.shift) {
            shiftSoleModifier = false
            shiftDisqualifiedUntilAllReleased = true
            shiftPressKeyCode = 0
        } else {
            if shiftSoleModifier {
                shiftSoleModifier = false
                shiftPressKeyCode = 0
            }
            shiftDisqualifiedUntilAllReleased = false
        }

        let resolvedChars = Self.effectiveCharacters(for: event)
        let keyCode = Self.effectiveKeyCode(for: event, characters: resolvedChars)
        let flags = event.modifierFlags
        let bareModifiers = flags.intersection([.command, .control, .option, .shift])
        let isPlainBackspace = (keyCode == 51 && flags.intersection([.command, .control, .option]).isEmpty)
        if !isPlainBackspace {
            lastAutoPairedCloseChar = nil
        }

        // Candidate management never commits the composition or reaches the host app.
        if !buffer.isEmpty, flagsForManagement(event) {
            switch keyCode {
            case 35: manageSelectedCandidate(.pin, client: sender); return true
            case 32: manageSelectedCandidate(.unpin, client: sender); return true
            case 51: manageSelectedCandidate(.forget, client: sender); return true
            default: break
            }
        }

        // Consume only Ctrl + period before generic shortcut pass-through. Do not
        // commit raw pinyin, move its caret, or rebuild the candidate panel.
        if keyCode == 47, bareModifiers == [.control] {
            if !event.isARepeat {
                AetherSettings.shared.isEnglishPunctuationEnabled.toggle()
                showPunctuationHUD(client: sender)
            }
            return true
        }

        // Consume Ctrl + Shift + F for Simplified/Traditional toggle while preserving any active composition.
        if keyCode == 3, bareModifiers == [.control, .shift] {
            if !event.isARepeat {
                AetherSettings.shared.isTraditionalChineseEnabled.toggle()
                showScriptHUD(client: sender)
                if !buffer.isEmpty {
                    updateCandidates(client: sender)
                }
            }
            return true
        }

        // Consume Ctrl + Shift + V to toggle ToolboxPanel on Clipboard tab
        if keyCode == 9, bareModifiers == [.control, .shift] {
            if !event.isARepeat {
                if !buffer.isEmpty {
                    commitRaw(client: sender)
                }
                toggleToolbox(tab: .clipboard, client: sender)
            }
            return true
        }

        // Consume Ctrl + Shift + E to toggle ToolboxPanel on Symbols tab
        if keyCode == 14, bareModifiers == [.control, .shift] {
            if !event.isARepeat {
                if !buffer.isEmpty {
                    commitRaw(client: sender)
                }
                toggleToolbox(tab: .symbols, client: sender)
            }
            return true
        }

        // Pass through Command / Control keyboard shortcuts instantly
        if flags.contains(.command) || flags.contains(.control) {
            if !buffer.isEmpty {
                commitRaw(client: sender)
            }
            return false
        }

        // Option / Meta shortcuts: preserve only AetherKey's own Option shortcuts during composition
        if flags.contains(.option) {
            if !buffer.isEmpty {
                switch keyCode {
                case 51: // Option + Delete -> delete previous syllable
                    let start = previousSyllableBoundary()
                    if start < compositionCursor {
                        replaceComposition(start..<compositionCursor, with: "")
                        if buffer.isEmpty {
                            resetComposition(client: sender)
                        } else {
                            updateCandidates(client: sender)
                        }
                    }
                    return true
                case 123: // Option + Left -> previous syllable boundary
                    compositionCursor = previousSyllableBoundary()
                    updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                    return true
                case 124: // Option + Right -> next syllable boundary
                    compositionCursor = nextSyllableBoundary()
                    updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                    return true
                case 48: // Option + Tab -> toggle scroll / paging view mode
                    toggleViewMode(client: sender)
                    return true
                default:
                    commitRaw(client: sender)
                    return false
                }
            } else {
                if keyCode == 51 {
                    clearPassThroughTracking()
                }
                return false
            }
        }

        // Intercept navigation/commit keys while floating ToolboxPanel is visible and composition buffer is empty
        if buffer.isEmpty && ToolboxPanelHolder.visibleTab != nil {
            if handleToolboxKeyEvent(keyCode: keyCode, characters: resolvedChars, bareModifiers: bareModifiers) {
                return true
            }
        }

        // If in English mode and buffer is empty, instant pass-through while syncing context
        if inputMode == .english && buffer.isEmpty {
            syncPassThroughContext(keyCode: keyCode, characters: resolvedChars)
            return false
        }

        // 2. State Machine: Buffer is Non-Empty (Composition in progress)
        // Handle editing and navigation keys by keyCode even if characters string is empty or private-use
        if !buffer.isEmpty {
            switch keyCode {
            // Backspace / Delete
            case 51:
                let start = max(0, compositionCursor - 1)
                guard start < compositionCursor else { return true }
                replaceComposition(start..<compositionCursor, with: "")
                if buffer.isEmpty {
                    resetComposition(client: sender)
                } else {
                    updateCandidates(client: sender)
                }
                return true

            // Forward Delete, Home and End edit the marked pinyin, not the document.
            case 117:
                if compositionCursor < buffer.count {
                    replaceComposition(compositionCursor..<(compositionCursor + 1), with: "")
                    updateCandidates(client: sender)
                }
                return true
            case 115:
                compositionCursor = 0
                updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                return true
            case 119:
                compositionCursor = buffer.count
                updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                return true
            // Escape
            case 53:
                resetComposition(client: sender)
                return true

            // Enter / Return -> Commit raw buffer as typed
            case 36, 76:
                commitRaw(client: sender)
                return true

            // Space -> Commit currently highlighted candidate
            case 49:
                commitCurrentSelection(client: sender)
                return true

            // Up Arrow
            case 126:
                moveSelection(delta: -1, client: sender)
                return true

            // Down Arrow
            case 125:
                moveSelection(delta: 1, client: sender)
                return true

            // Left Arrow / Right Arrow
            case 123 where AetherSettings.shared.isFourArrowSelectionEnabled:
                moveSelection(delta: -1, client: sender)
                return true
            case 124 where AetherSettings.shared.isFourArrowSelectionEnabled:
                moveSelection(delta: 1, client: sender)
                return true
            case 123:
                compositionCursor = max(0, compositionCursor - 1)
                updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                return true
            case 124:
                compositionCursor = min(buffer.count, compositionCursor + 1)
                updateClientMarkedText(client: sender); renderPanel(client: sender, requeryCaret: false)
                return true

            // Page Previous: '-' (27), PgUp (116), or ',' (43) when enabled
            case 27 where !flags.contains(.shift) && !isCalculatorComposition,
                 116:
                flipPage(delta: -1, client: sender)
                return true
            case 43 where bareModifiers.isEmpty && !isCalculatorComposition && AetherSettings.shared.isCommaPeriodPagingEnabled:
                flipPage(delta: -1, client: sender)
                return true

            // Page Next: '=' (24), PgDn (121), or '.' (47) when enabled
            case 24 where !flags.contains(.shift) && !isCalculatorComposition,
                 121:
                flipPage(delta: 1, client: sender)
                return true
            case 47 where bareModifiers.isEmpty && !isCalculatorComposition && AetherSettings.shared.isCommaPeriodPagingEnabled:
                flipPage(delta: 1, client: sender)
                return true

            // Semicolon second-candidate quick selection
            case 41 where bareModifiers.isEmpty
                && !isCalculatorComposition
                && AetherSettings.shared.isSemicolonSecondCandidateEnabled
                && !(schemeUsesSemicolonFinal && acceptsSemicolonFinal):
                let pageCands = candidatesForCurrentPage()
                if pageCands.count >= 2 {
                    commitCandidate(pageCands[1], client: sender)
                    return true
                }

            // '[' (33) and ']' (30): word-to-char (以词定字) or paging
            case 33 where bareModifiers.isEmpty && !isCalculatorComposition,
                 30 where bareModifiers.isEmpty && !isCalculatorComposition:
                let useFirst = (keyCode == 33)
                if AetherSettings.shared.bracketKeyBehavior == .wordToChar,
                   commitWordToChar(useFirst: useFirst, client: sender) {
                    return true
                }
                flipPage(delta: useFirst ? -1 : 1, client: sender)
                return true

            // Tab key (48): Sogou-style 卷轴 / 翻页模式切换 与 候选词流转
            case 48:
                if flags.contains(.shift) || resolvedChars == "\u{19}" {
                    // Shift + Tab: Move selection backwards
                    moveSelection(delta: -1, client: sender)
                    return true
                } else {
                    // Tab: Navigate selection forward
                    moveSelection(delta: 1, client: sender)
                    return true
                }

            default:
                break
            }
        }

        // 3. State Machine: Buffer is Empty
        if buffer.isEmpty {
            if isPlainBackspace {
                for entry in lastLearnedCommits {
                    UserLexicon.shared.rollbackCommit(pinyin: entry.pinyin, word: entry.word)
                }
                lastLearnedCommits.removeAll()
                if let bg = lastLearnedBigram {
                    UserLexicon.shared.rollbackBigram(prev: bg.prev, next: bg.next)
                    lastLearnedBigram = nil
                }
                lastCommittedWordForBigram = nil
                if lastCommitWasSmartPunctuation {
                    punctuation.rollbackLastQuoteIfNeeded()
                    lastCommitWasSmartPunctuation = false
                }
                if let closeChar = lastAutoPairedCloseChar {
                    lastAutoPairedCloseChar = nil
                    activeAutoPairCloseChar = nil
                    if shouldTriggerPairedForwardDelete(closeChar: closeChar, client: sender) {
                        _ = (forwardDeleteHandler ?? defaultForwardDelete)()
                    }
                }
                lastCommittedChar = nil
                if !committedContext.isEmpty {
                    committedContext.removeLast()
                }
                committedContextEnd = nil
                return false
            }
            if [123, 124, 125, 126, 115, 119, 116, 121, 36, 76].contains(keyCode) {
                clearPassThroughTracking()
                return false
            }
        }

        // Intercept characters for composition insertion and punctuation
        guard let characters = resolvedChars, !characters.isEmpty else {
            return false
        }

        if buffer.isEmpty {
            if Self.numpadKeyCodes.contains(keyCode) {
                syncPassThroughContext(keyCode: keyCode, characters: characters)
                return false
            }

            if let firstChar = characters.first, firstChar.isASCII && firstChar.isLetter {
                // Uppercase ASCII letters (Shift+Letter or CapsLock) pass through directly in Chinese mode
                if firstChar.isUppercase {
                    commitUppercasePassThrough(characters, client: sender)
                    return true
                }

                // Lowercase 'a'...'z' or 'v' -> Begin composition
                beginComposition(with: characters, client: sender)
                return true
            }

            // Check Smart Punctuation in Chinese mode
            if inputMode == .chinese,
               let firstChar = characters.first,
               punctuation.isPunctuation(firstChar) {
                commitSmartPunctuation(firstChar, client: sender)
                return true
            }

            // Record raw space, digit, or visible ASCII character for contextual decimal/Pangu tracking
            syncPassThroughContext(keyCode: keyCode, characters: characters)

            // Unhandled pass-through
            return false
        }

        if Self.isPrivateUseFunctionKey(characters) {
            return true
        }

        switch handleCompositionCharacterInput(
            characters,
            allowBarePrintableFallback: bareModifiers.subtracting([.shift]).isEmpty,
            isNumpadOperator: Self.numpadOperatorKeyCodes.contains(keyCode),
            client: sender
        ) {
        case .consumed:
            return true
        case .passThrough, .unhandled:
            return false
        }
    }

    // MARK: - Keybinding Command & Text Stream Fallbacks
    public override func didCommand(by aSelector: Selector!, client sender: Any!) -> Bool {
        self.activeClient = sender as AnyObject?
        onMainActor { Self.currentActive = self }
        if isSecureEventInputProvider() {
            if !buffer.isEmpty {
                resetComposition(client: sender)
            }
            return false
        }
        guard let aSelector else { return false }

        if buffer.isEmpty {
            guard ToolboxPanelHolder.visibleTab != nil else { return false }
            switch aSelector {
            case #selector(NSResponder.cancelOperation(_:)):
                return handleToolboxKeyEvent(keyCode: 53, characters: nil, bareModifiers: [])
            case #selector(NSResponder.moveUp(_:)):
                return handleToolboxKeyEvent(keyCode: 126, characters: nil, bareModifiers: [])
            case #selector(NSResponder.moveDown(_:)):
                return handleToolboxKeyEvent(keyCode: 125, characters: nil, bareModifiers: [])
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                return handleToolboxKeyEvent(keyCode: 36, characters: nil, bareModifiers: [])
            case #selector(NSResponder.insertTab(_:)):
                return handleToolboxKeyEvent(keyCode: 48, characters: nil, bareModifiers: [])
            case #selector(NSResponder.insertBacktab(_:)):
                return handleToolboxKeyEvent(keyCode: 48, characters: "\u{19}", bareModifiers: [.shift])
            default:
                return false
            }
        }

        switch aSelector {
        case #selector(NSResponder.deleteBackward(_:)):
            let start = max(0, compositionCursor - 1)
            guard start < compositionCursor else { return true }
            replaceComposition(start..<compositionCursor, with: "")
            if buffer.isEmpty {
                resetComposition(client: sender)
            } else {
                updateCandidates(client: sender)
            }
            return true
        case #selector(NSResponder.deleteWordBackward(_:)):
            let start = previousSyllableBoundary()
            guard start < compositionCursor else { return true }
            replaceComposition(start..<compositionCursor, with: "")
            if buffer.isEmpty {
                resetComposition(client: sender)
            } else {
                updateCandidates(client: sender)
            }
            return true
        case #selector(NSResponder.deleteForward(_:)):
            if compositionCursor < buffer.count {
                replaceComposition(compositionCursor..<(compositionCursor + 1), with: "")
                if buffer.isEmpty {
                    resetComposition(client: sender)
                } else {
                    updateCandidates(client: sender)
                }
            }
            return true
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            commitRaw(client: sender)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            resetComposition(client: sender)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(delta: -1, client: sender)
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(delta: 1, client: sender)
            return true
        case #selector(NSResponder.moveLeft(_:)):
            if AetherSettings.shared.isFourArrowSelectionEnabled {
                moveSelection(delta: -1, client: sender)
            } else {
                compositionCursor = max(0, compositionCursor - 1)
                updateClientMarkedText(client: sender); renderPanel(client: sender)
            }
            return true
        case #selector(NSResponder.moveRight(_:)):
            if AetherSettings.shared.isFourArrowSelectionEnabled {
                moveSelection(delta: 1, client: sender)
            } else {
                compositionCursor = min(buffer.count, compositionCursor + 1)
                updateClientMarkedText(client: sender); renderPanel(client: sender)
            }
            return true
        case #selector(NSResponder.moveWordLeft(_:)):
            compositionCursor = previousSyllableBoundary()
            updateClientMarkedText(client: sender); renderPanel(client: sender)
            return true
        case #selector(NSResponder.moveWordRight(_:)):
            compositionCursor = nextSyllableBoundary()
            updateClientMarkedText(client: sender); renderPanel(client: sender)
            return true
        case #selector(NSResponder.insertTab(_:)):
            moveSelection(delta: 1, client: sender)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            moveSelection(delta: -1, client: sender)
            return true
        case #selector(NSResponder.moveToBeginningOfLine(_:)),
             #selector(NSResponder.moveToBeginningOfDocument(_:)):
            compositionCursor = 0
            updateClientMarkedText(client: sender); renderPanel(client: sender)
            return true
        case #selector(NSResponder.moveToEndOfLine(_:)),
             #selector(NSResponder.moveToEndOfDocument(_:)):
            compositionCursor = buffer.count
            updateClientMarkedText(client: sender); renderPanel(client: sender)
            return true
        case #selector(NSResponder.pageUp(_:)),
             #selector(NSResponder.scrollPageUp(_:)):
            flipPage(delta: -1, client: sender)
            return true
        case #selector(NSResponder.pageDown(_:)),
             #selector(NSResponder.scrollPageDown(_:)):
            flipPage(delta: 1, client: sender)
            return true
        default:
            return false
        }
    }

    public override func mouseDown(
        onCharacterIndex index: Int,
        coordinate point: NSPoint,
        withModifier flags: Int,
        continueTracking keepTracking: UnsafeMutablePointer<ObjCBool>!,
        client sender: Any!
    ) -> Bool {
        self.activeClient = sender as AnyObject?
        onMainActor { Self.currentActive = self }
        guard !buffer.isEmpty else { return false }
        let clamped = max(0, min(index, buffer.count))
        compositionCursor = clamped
        updateClientMarkedText(client: sender)
        renderPanel(client: sender)
        keepTracking?.pointee = false
        return true
    }

    // MARK: - Text Stream Fallback for Standard Text Fields
    public override func inputText(_ string: String!, client sender: Any!) -> Bool {
        guard let string = string, !string.isEmpty else { return false }
        self.activeClient = sender as AnyObject?
        onMainActor { Self.currentActive = self }
        if isSecureEventInputProvider() {
            if !buffer.isEmpty {
                resetComposition(client: sender)
            }
            return false
        }
        synchronizeManualMode(client: sender)

        let toolboxVisibleAtStart = buffer.isEmpty && ToolboxPanelHolder.visibleTab != nil
        if inputMode == .english && buffer.isEmpty && !toolboxVisibleAtStart {
            let visible = string.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            if !visible.isEmpty {
                let visibleStr = String(String.UnicodeScalarView(visible))
                recordPassThroughText(visibleStr)
            }
            return false
        }

        var handled = false
        for char in string {
            let charStr = String(char)
            if buffer.isEmpty {
                if ToolboxPanelHolder.visibleTab != nil,
                   handleToolboxTextCharacter(char) {
                    handled = true
                    continue
                }
                if inputMode == .english {
                    if !char.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) {
                        if handled {
                            clearPassThroughTracking()
                            commitDirect(text: charStr, client: sender)
                        } else {
                            recordPassThroughText(charStr)
                        }
                    }
                    continue
                }
                if char.isASCII && char.isLetter {
                    lastAutoPairedCloseChar = nil
                    if char.isUppercase {
                        commitUppercasePassThrough(charStr, client: sender)
                    } else {
                        beginComposition(with: charStr, client: sender)
                    }
                    handled = true
                } else if inputMode == .chinese && punctuation.isPunctuation(char) {
                    commitSmartPunctuation(char, client: sender)
                    handled = true
                } else if !Self.isPrivateUseFunctionKey(charStr),
                          !char.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) {
                    if handled {
                        let targetClient = resolveClient(sender)
                        let formatted = (!char.isASCII && AetherSettings.shared.isPanguSpacingEnabled)
                            ? PanguSpacing.shared.formatCommitText(
                                preceding: effectivePrecedingChar(client: targetClient),
                                committing: charStr
                            )
                            : charStr
                        lastLearnedCommits.removeAll()
                        lastCommitWasSmartPunctuation = false
                        lastAutoPairedCloseChar = nil
                        commitDirect(text: formatted, client: targetClient)
                    } else {
                        recordPassThroughText(charStr)
                    }
                }
            } else {
                if char == "\u{7F}" || char == "\u{08}" {
                    let start = max(0, compositionCursor - 1)
                    if start < compositionCursor {
                        replaceComposition(start..<compositionCursor, with: "")
                        if buffer.isEmpty {
                            resetComposition(client: sender)
                        } else {
                            updateCandidates(client: sender)
                        }
                    }
                    handled = true
                } else if char == "\u{1B}" {
                    resetComposition(client: sender)
                    handled = true
                } else if char == " " {
                    commitCurrentSelection(client: sender)
                    handled = true
                } else if char == "\n" || char == "\r" || char == "\u{03}" {
                    commitRaw(client: sender)
                    handled = true
                } else if char == "\t" {
                    moveSelection(delta: 1, client: sender)
                    handled = true
                } else if char == "\u{19}" {
                    moveSelection(delta: -1, client: sender)
                    handled = true
                } else if !isCalculatorComposition && char == "-" {
                    flipPage(delta: -1, client: sender)
                    handled = true
                } else if !isCalculatorComposition && char == "=" {
                    flipPage(delta: 1, client: sender)
                    handled = true
                } else if !isCalculatorComposition && AetherSettings.shared.isCommaPeriodPagingEnabled && char == "," {
                    flipPage(delta: -1, client: sender)
                    handled = true
                } else if !isCalculatorComposition && AetherSettings.shared.isCommaPeriodPagingEnabled && char == "." {
                    flipPage(delta: 1, client: sender)
                    handled = true
                } else if !isCalculatorComposition && (char == "[" || char == "]") {
                    let useFirst = (char == "[")
                    if !(AetherSettings.shared.bracketKeyBehavior == .wordToChar
                         && commitWordToChar(useFirst: useFirst, client: sender)) {
                        flipPage(delta: useFirst ? -1 : 1, client: sender)
                    }
                    handled = true
                } else if !isCalculatorComposition
                            && AetherSettings.shared.isSemicolonSecondCandidateEnabled
                            && !(schemeUsesSemicolonFinal && acceptsSemicolonFinal)
                            && char == ";",
                          candidatesForCurrentPage().count >= 2 {
                    commitCandidate(candidatesForCurrentPage()[1], client: sender)
                    handled = true
                } else if Self.isPrivateUseFunctionKey(charStr) {
                    handled = true
                } else {
                    switch handleCompositionCharacterInput(
                        charStr,
                        allowBarePrintableFallback: true,
                        isNumpadOperator: false,
                        client: sender
                    ) {
                    case .consumed:
                        handled = true
                    case .passThrough:
                        if handled {
                            let targetClient = resolveClient(sender)
                            let formatted = AetherSettings.shared.isPanguSpacingEnabled
                                ? PanguSpacing.shared.formatCommitText(
                                    preceding: effectivePrecedingChar(client: targetClient),
                                    committing: charStr
                                )
                                : charStr
                            lastLearnedCommits.removeAll()
                            lastCommitWasSmartPunctuation = false
                            lastAutoPairedCloseChar = nil
                            commitDirect(text: formatted, client: targetClient)
                        } else {
                            recordPassThroughText(charStr)
                        }
                    case .unhandled:
                        break
                    }
                }
            }
        }
        return handled
    }

    private enum CompositionCharOutcome {
        case consumed
        case passThrough
        case unhandled
    }

    private func handleCompositionCharacterInput(
        _ characters: String,
        allowBarePrintableFallback: Bool,
        isNumpadOperator: Bool,
        client: Any?
    ) -> CompositionCharOutcome {
        guard let firstChar = characters.first else { return .unhandled }

        let isVModeMath = (isCalculatorComposition || (buffer == "v" && compositionScheme != .wubi86))
            && !VModeCalculator.isMacroKeywordMode(buffer)

        // Numeric selection keys 1 - 9
        if firstChar.isNumber, let digit = firstChar.wholeNumberValue, (1...9).contains(digit) {
            if isVModeMath {
                insertComposition(String(firstChar), client: client)
                updateCandidates(client: client)
                return .consumed
            }
            let pageCandidates = candidatesForCurrentPage()
            let targetIdx = digit - 1
            if targetIdx < pageCandidates.count {
                commitCandidate(pageCandidates[targetIdx], client: client)
            }
            return .consumed
        }

        // '0' key: math expression in v-mode, otherwise commit selection + '0'
        if firstChar == "0" {
            if isCalculatorComposition || (buffer == "v" && compositionScheme != .wubi86) {
                if !VModeCalculator.isMacroKeywordMode(buffer) {
                    insertComposition("0", client: client)
                    updateCandidates(client: client)
                }
            } else {
                commitSelectionAndDirectText("0", client: client)
            }
            return .consumed
        }

        // Character appending: ASCII letters (preserving original case in rawBuffer), math operators, or apostrophe
        if (firstChar == ";" && schemeUsesSemicolonFinal && acceptsSemicolonFinal)
            || (firstChar.isASCII && firstChar.isLetter)
            || (firstChar == "'" && (compositionScheme != .wubi86 || buffer.hasPrefix("z")))
            || (isCalculatorComposition && !VModeCalculator.isMacroKeywordMode(buffer) && "+-*/.()^%".contains(firstChar)) {
            appendCode(characters, client: client)
            if partialComposedText.isEmpty {
                originalFullBuffer = buffer
            }
            updateCandidates(client: client)
            return .consumed
        }

        // Numpad operators outside v-mode math commit selection and emit half-width ASCII
        if isNumpadOperator {
            commitSelectionAndDirectText(characters, client: client)
            return .consumed
        }

        // Punctuation typed during composition: commit candidate first, then punctuation
        if punctuation.isPunctuation(firstChar) {
            commitCurrentSelection(client: client)
            commitSmartPunctuation(firstChar, client: client)
            return .consumed
        }

        // Zero-leakage for any other printable ASCII character
        if allowBarePrintableFallback,
           firstChar.isASCII,
           !characters.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) {
            commitSelectionAndDirectText(characters, client: client)
            return .consumed
        }

        // Non-ASCII text (e.g. injected directly by a remote desktop client's local IME):
        // commit current composition and let the injected character pass through untouched.
        if !firstChar.isASCII,
           !Self.isPrivateUseFunctionKey(characters),
           !characters.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) {
            commitCurrentSelection(client: client)
            return .passThrough
        }

        return .unhandled
    }

    private func handleToolboxTextCharacter(_ char: Character) -> Bool {
        switch char {
        case "\u{1B}":
            return handleToolboxKeyEvent(keyCode: 53, characters: String(char), bareModifiers: [])
        case "\r", "\n", "\u{03}":
            return handleToolboxKeyEvent(keyCode: 36, characters: String(char), bareModifiers: [])
        case " ":
            return handleToolboxKeyEvent(keyCode: 49, characters: String(char), bareModifiers: [])
        case "\t":
            return handleToolboxKeyEvent(keyCode: 48, characters: String(char), bareModifiers: [])
        case "\u{19}":
            return handleToolboxKeyEvent(keyCode: 48, characters: String(char), bareModifiers: [.shift])
        case "\u{F700}":
            return handleToolboxKeyEvent(keyCode: 126, characters: String(char), bareModifiers: [])
        case "\u{F701}":
            return handleToolboxKeyEvent(keyCode: 125, characters: String(char), bareModifiers: [])
        default:
            if let digit = char.wholeNumberValue, (1...9).contains(digit) {
                return handleToolboxKeyEvent(keyCode: 0, characters: String(char), bareModifiers: [])
            }
            return false
        }
    }

    private func clearPassThroughTracking() {
        lastLearnedCommits.removeAll()
        lastCommittedWordForBigram = nil
        lastLearnedBigram = nil
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        activeAutoPairCloseChar = nil
        lastCommittedChar = nil
        committedContext = ""
        committedContextEnd = nil
    }

    private func recordPassThroughText(_ text: String) {
        guard let last = text.last else { return }
        lastLearnedCommits.removeAll()
        lastCommittedWordForBigram = nil
        lastLearnedBigram = nil
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        lastCommittedChar = last
        committedContext = String((committedContext + text).suffix(24))
        committedContextEnd = nil
    }

    private func commitUppercasePassThrough(_ text: String, client: Any?) {
        let targetClient = resolveClient(client)
        let preceding = effectivePrecedingChar(client: targetClient)
        let formatted = AetherSettings.shared.isPanguSpacingEnabled
            ? PanguSpacing.shared.formatCommitText(preceding: preceding, committing: text)
            : text
        lastLearnedCommits.removeAll()
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        commitDirect(text: formatted, client: targetClient)
    }

    private func beginComposition(with text: String, client: Any?) {
        insertComposition(text.lowercased(), client: client)
        originalFullBuffer = buffer
        partialComposedText = ""
        updateCandidates(client: client)
    }

    private func commitSelectionAndDirectText(_ text: String, client: Any?) {
        commitCurrentSelection(client: client)
        lastLearnedCommits.removeAll()
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        commitDirect(text: text, client: client)
    }

    private func replaceComposition(_ range: Range<Int>, with text: String) {
        let clampedLower = max(0, min(range.lowerBound, buffer.count))
        let clampedUpper = max(clampedLower, min(range.upperBound, buffer.count))
        let start = buffer.index(buffer.startIndex, offsetBy: clampedLower)
        let end = buffer.index(buffer.startIndex, offsetBy: clampedUpper)

        let rawClampedLower = max(0, min(range.lowerBound, rawBuffer.count))
        let rawClampedUpper = max(rawClampedLower, min(range.upperBound, rawBuffer.count))
        let rawStart = rawBuffer.index(rawBuffer.startIndex, offsetBy: rawClampedLower)
        let rawEnd = rawBuffer.index(rawBuffer.startIndex, offsetBy: rawClampedUpper)
        rawBuffer.replaceSubrange(rawStart..<rawEnd, with: text)

        let lowered = text.lowercased()
        let keepCase = isCalculatorComposition || (buffer.isEmpty && lowered.hasPrefix("v"))
        let normalized = (keepCase || lowered.count != text.count) ? text : lowered
        buffer.replaceSubrange(start..<end, with: normalized)
        compositionCursor = clampedLower + normalized.count
        // Rebuild the full reading after an edit, including already selected prefixes.
        if partialComposedText.isEmpty {
            originalFullBuffer = buffer
        } else {
            let replacedCount = clampedUpper - clampedLower
            let consumedLength = max(0, originalFullBuffer.count - (buffer.count - normalized.count + replacedCount))
            originalFullBuffer = String(originalFullBuffer.prefix(consumedLength)) + buffer
        }
    }

    private func appendCode(_ text: String, client: Any?) {
        if compositionScheme == .wubi86 {
            let lower = text.lowercased()
            guard lower.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 == "'" && buffer.hasPrefix("z")) }) else { return }
            if !buffer.hasPrefix("z"), buffer.count == 4 {
                // Editing a full code is allowed after deleting a letter. At the end,
                // the fifth root commits the highlighted word and starts a new code.
                guard compositionCursor == buffer.count,
                      let selected = candidatesForCurrentPage().dropFirst(selectedIndexInPage).first,
                      selected.comment != "英" else { return }
                commitCurrentSelection(client: client)
            }
        }
        insertComposition(text, client: client)
    }

    private func insertComposition(_ text: String, client: Any? = nil) {
        if buffer.isEmpty {
            let resolved = resolveClient(client)
            compositionGeneration += 1
            compositionScheme = AetherSettings.shared.pinyinScheme
            candidateViewMode = AetherSettings.shared.defaultViewMode
            compositionContext = precedingContext(client: resolved)
            if !compositionContext.isEmpty && committedContext.isEmpty {
                committedContext = compositionContext
            }
            compositionPrecedingChar = effectivePrecedingChar(client: resolved)
            // Defer caret query until after updateClientMarkedText sends setMarkedText so
            // grid/cell hosts (e.g. Excel) enter cell edit mode before geometry is queried.
            lastCompositionCaretRect = nil
            onMainActor { CandidatePanelHolder.resetAnchorIfCreated() }
        }
        replaceComposition(compositionCursor..<compositionCursor, with: text)
    }

    private func effectiveBundleIdentifier(from client: Any?) -> String? {
        if let raw = cachedMetadata(for: resolveClient(client)).bundleID {
            return raw
        }
        if let provided = frontmostBundleIdentifierProvider?()?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !provided.isEmpty {
            return provided
        }
        let isRunningTests = NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
        if !isRunningTests,
           let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !frontmost.isEmpty {
            return frontmost
        }
        return nil
    }

    private func compatibilityProfile(for client: Any?) -> HostCompatibilityProfile {
        ContextDetector.shared.compatibilityProfile(for: effectiveBundleIdentifier(from: client))
    }

    private func avoidsSurroundingTextQueries(client: IMKTextInput) -> Bool {
        compatibilityProfile(for: client).avoidsSurroundingTextQueries
    }

    private func precedingContext(client: Any?) -> String {
        guard let textInput = resolveClient(client) as? IMKTextInput else { return "" }
        if avoidsSurroundingTextQueries(client: textInput) {
            return PinyinContext.suffix(committedContext)
        }
        let selection = textInput.selectedRange()
        guard Self.isValidSelectionRange(selection), selection.location > 0, selection.length == 0 else { return "" }
        // Ask for a small UTF-16 window. A host may decline this request.
        let start = max(0, selection.location - 24)
        if let text = textInput.attributedSubstring(from: NSRange(location: start, length: selection.location - start))?.string {
            return PinyinContext.suffix(text)
        }
        return committedContextEnd == selection.location ? PinyinContext.suffix(committedContext) : ""
    }

    private var schemeUsesSemicolonFinal: Bool {
        compositionScheme == .microsoft || compositionScheme == .sogou
    }

    private var acceptsSemicolonFinal: Bool {
        let prefix = String(buffer.prefix(compositionCursor))
        return (prefix.split(separator: "'", omittingEmptySubsequences: false).last?.count ?? 0) % 2 == 1
    }

    private var compositionBoundaries: [Int] {
        if pendingWarmup() != nil || compositionScheme == .wubi86 || isUModeComposition { return Array(1...max(1, buffer.count)) }
        if compositionScheme == .full || isCalculatorComposition {
            return PinyinEngine.shared.segmentTokens(rawInput: buffer).map(\.rawEndOffset)
        }
        return DoublePinyin.tokens(buffer, scheme: compositionScheme)?.map(\.rawEnd) ?? [buffer.count]
    }

    private func previousSyllableBoundary() -> Int {
        let boundaries = [0] + compositionBoundaries
        return boundaries.last(where: { $0 < compositionCursor }) ?? 0
    }

    private func nextSyllableBoundary() -> Int {
        compositionBoundaries
            .first(where: { $0 > compositionCursor }) ?? buffer.count
    }

    private func flagsForManagement(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.control, .option]
    }

    private func candidateReading(_ candidate: Candidate) -> String {
        candidate.pinyin ?? String(buffer.prefix(candidate.consumedInputLength > 0 ? candidate.consumedInputLength : buffer.count))
    }

    private func manageSelectedCandidate(_ action: CandidateAction, client: Any?) {
        let candidates = candidatesForCurrentPage()
        guard candidates.indices.contains(selectedIndexInPage) else { return }
        manageCandidate(candidates[selectedIndexInPage], action: action, client: client)
    }

    private func manageCandidate(_ candidate: Candidate, action: CandidateAction, client: Any?) {
        guard !isCalculatorComposition, !isUModeComposition, !candidate.isEmoji, !candidate.isVMode,
              candidate.comment != "英", candidate.comment != "常用语" else { return }
        let reading = candidateReading(candidate)
        let targetWord = candidate.canonicalText
        switch action {
        case .pin: UserLexicon.shared.setPinned(targetWord, for: reading, pinned: true)
        case .unpin: UserLexicon.shared.setPinned(targetWord, for: reading, pinned: false)
        case .forget: UserLexicon.shared.forget(targetWord, for: reading)
        }
        updateCandidates(client: client)
    }

    // MARK: - Shift Single-Tap & Caps Lock Toggle + Status HUD
    private func isAllowedShiftKeyCode(_ keyCode: UInt16) -> Bool {
        switch AetherSettings.shared.shiftSwitchMode {
        case .both:
            return keyCode == 56 || keyCode == 60 || keyCode == 0
        case .leftOnly:
            return keyCode == 56
        case .rightOnly:
            return keyCode == 60
        case .disabled:
            return false
        }
    }

    private func handleFlagsChanged(event: NSEvent, client: Any?) {
        let isCapsOn = event.modifierFlags.contains(.capsLock)
        let capsChanged = (isCapsOn != lastCapsLockOn)
        if event.keyCode == 57 || (event.keyCode == 0 && capsChanged) {
            lastCapsLockOn = isCapsOn
            shiftSoleModifier = false
            shiftPressKeyCode = 0
            let otherMods = event.modifierFlags.intersection([.shift, .command, .control, .option])
            if capsChanged && otherMods.isEmpty && AetherSettings.shared.capsLockSwitchMode == .toggleChineseEnglish {
                toggleInputMode(client: client, showHUD: true)
            }
            return
        }
        if capsChanged {
            lastCapsLockOn = isCapsOn
        }

        let relevant = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if relevant == [.shift] {
            if !shiftDisqualifiedUntilAllReleased && !shiftSoleModifier {
                shiftPressTime = CACurrentMediaTime()
                shiftSoleModifier = true
                shiftPressKeyCode = event.keyCode
            }
        } else if relevant.isEmpty {
            let duration = CACurrentMediaTime() - shiftPressTime
            var clickedDuringShift = false
            if event.timestamp > 0 && duration > 0 {
                let leftAgo = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
                let rightAgo = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown)
                clickedDuringShift = (leftAgo > 0 && leftAgo < duration) || (rightAgo > 0 && rightAgo < duration)
            }
            if shiftSoleModifier && !shiftDisqualifiedUntilAllReleased && !clickedDuringShift
                && isAllowedShiftKeyCode(shiftPressKeyCode)
                && duration >= 0 && duration < 0.50 {
                toggleInputMode(client: client, showHUD: true)
            }
            shiftSoleModifier = false
            shiftDisqualifiedUntilAllReleased = false
            shiftPressTime = 0
            shiftPressKeyCode = 0
        } else {
            shiftSoleModifier = false
            shiftDisqualifiedUntilAllReleased = true
            shiftPressTime = 0
            shiftPressKeyCode = 0
        }
    }

    private func toggleInputMode(client: Any?, showHUD: Bool) {
        let targetClient = resolveClient(client)
        synchronizeManualMode(client: targetClient)
        let switchingToEnglish = (inputMode != .english)
        let targetMode: InputMode = switchingToEnglish ? .english : .chinese

        if switchingToEnglish && !buffer.isEmpty {
            switch AetherSettings.shared.switchToEnglishBufferAction {
            case .commitRaw:
                commitRaw(client: targetClient)
            case .commitSelected:
                commitCurrentSelection(client: targetClient)
                if !buffer.isEmpty {
                    resetComposition(client: targetClient)
                }
            case .clear:
                resetComposition(client: targetClient)
            }
        } else if !switchingToEnglish && !buffer.isEmpty {
            commitRaw(client: targetClient)
        }

        inputMode = targetMode
        saveManualMode(targetMode, for: targetClient)
        lastAutoPairedCloseChar = nil
        activeAutoPairCloseChar = nil

        if showHUD {
            let anchor = queryHostCaretRect(client: targetClient)
            let level = (targetClient as? IMKTextInput)?.windowLevel()
            let elevated = compatibilityProfile(for: targetClient).usesElevatedOverlayWindowLevel
            let badge = targetMode == .chinese ? "中" : "EN"
            let title = targetMode == .chinese ? "中文输入" : "英文模式"
            let isAccent = targetMode == .chinese
            onMainActor {
                StatusHUDHolder.shared.show(
                    badge: badge,
                    title: title,
                    isAccent: isAccent,
                    anchorRect: anchor,
                    clientWindowLevel: level,
                    elevatedOverlay: elevated
                )
            }
        }
    }

    private func showPunctuationHUD(client: Any?) {
        let targetClient = resolveClient(client)
        let anchor = queryHostCaretRect(client: targetClient)
        let level = (targetClient as? IMKTextInput)?.windowLevel()
        let elevated = compatibilityProfile(for: targetClient).usesElevatedOverlayWindowLevel
        let isEnglishPunct = AetherSettings.shared.isEnglishPunctuationEnabled
        let badge = isEnglishPunct ? "." : "。"
        let title = isEnglishPunct ? "英文标点" : "中文标点"
        onMainActor {
            StatusHUDHolder.shared.show(
                badge: badge,
                title: title,
                isAccent: !isEnglishPunct,
                anchorRect: anchor,
                clientWindowLevel: level,
                elevatedOverlay: elevated
            )
        }
    }

    private func showScriptHUD(client: Any?) {
        let targetClient = resolveClient(client)
        let anchor = queryHostCaretRect(client: targetClient)
        let level = (targetClient as? IMKTextInput)?.windowLevel()
        let elevated = compatibilityProfile(for: targetClient).usesElevatedOverlayWindowLevel
        let isTraditional = AetherSettings.shared.isTraditionalChineseEnabled
        let badge = isTraditional ? "繁" : "简"
        let title = isTraditional ? "繁体中文" : "简体中文"
        onMainActor {
            StatusHUDHolder.shared.show(
                badge: badge,
                title: title,
                isAccent: true,
                anchorRect: anchor,
                clientWindowLevel: level,
                elevatedOverlay: elevated
            )
        }
    }

    private func onMainActor(_ block: @MainActor @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { block() }
        } else {
            Task { @MainActor in block() }
        }
    }

    // Hosts can reuse an already-active controller or deliver input without
    // activateServer. Read the application's latest explicit choice at entry.
    // Preserve an in-progress composition (including calculator mode).
    private func synchronizeManualMode(client: Any?) {
        guard buffer.isEmpty, let mode = savedManualMode(for: client) else { return }
        inputMode = mode
    }

    private func resolvedClientKey(for client: Any?) -> String? {
        let meta = cachedMetadata(for: client)
        if let bundle = meta.bundleID {
            return "app:\(bundle)"
        }
        if let unique = meta.uniqueID {
            return "client:\(unique)"
        }
        return nil
    }

    private func savedManualMode(for client: Any?) -> InputMode? {
        guard let id = resolvedClientKey(for: client) else { return nil }
        Self.manualModeLock.lock()
        defer { Self.manualModeLock.unlock() }
        return Self.manualModeOverrides[id]
    }

    private func saveManualMode(_ mode: InputMode, for client: Any?) {
        guard let id = resolvedClientKey(for: client) else { return }
        Self.manualModeLock.lock()
        Self.manualModeOverrides[id] = mode
        Self.manualModeLock.unlock()
    }

    private static func clientIdentifier(for client: Any?) -> String? {
        guard let textInput = client as? IMKTextInput else { return nil }
        // Input sessions can be recreated when a host rebuilds or refocuses its
        // editor. Keep the user's explicit mode choice for the application,
        // rather than resetting to Chinese for each new session identifier.
        if let bundle = textInput.bundleIdentifier(), !bundle.isEmpty {
            return "app:\(bundle)"
        }
        if let unique = textInput.uniqueClientIdentifierString(), !unique.isEmpty {
            return "client:\(unique)"
        }
        return nil
    }

    private static func clearManualMode(for client: Any?, bundleIdentifier: String? = nil) {
        let id = clientIdentifier(for: client)
        manualModeLock.lock()
        defer { manualModeLock.unlock() }
        if let id {
            manualModeOverrides.removeValue(forKey: id)
        }
        if let bundle = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty {
            manualModeOverrides.removeValue(forKey: "app:\(bundle)")
        }
    }

    private func syncPassThroughContext(keyCode: UInt16, characters: String?) {
        if keyCode == 51 {
            lastLearnedCommits.removeAll()
            lastCommitWasSmartPunctuation = false
            lastCommittedChar = nil
            if !committedContext.isEmpty {
                committedContext.removeLast()
            }
            committedContextEnd = nil
            return
        }
        if [117, 123, 124, 125, 126, 115, 119, 116, 121, 36, 76].contains(keyCode) {
            clearPassThroughTracking()
            return
        }
        guard let chars = characters, !chars.isEmpty,
              !Self.isPrivateUseFunctionKey(chars),
              !chars.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains),
              let last = chars.last else { return }
        if let scalar = last.unicodeScalars.first, (0xF700...0xF8FF).contains(scalar.value) {
            return
        }
        recordPassThroughText(chars)
    }

    private func effectivePrecedingContext(client: Any?) -> String {
        if let textInput = resolveClient(client) as? IMKTextInput {
            if avoidsSurroundingTextQueries(client: textInput) {
                return committedContext
            }
            let selection = textInput.selectedRange()
            if Self.isValidSelectionRange(selection) {
                if selection.location == 0 {
                    if textInput.attributedSubstring(from: NSRange(location: 0, length: 0)) != nil {
                        return ""
                    }
                } else if selection.location > 0 {
                    let len = min(24, selection.location)
                    let start = selection.location - len
                    if let preceding = textInput.attributedSubstring(from: NSRange(location: start, length: len))?.string {
                        return preceding
                    }
                    if let knownEnd = committedContextEnd, selection.location != knownEnd {
                        return ""
                    }
                }
            }
        }
        return committedContext
    }

    private func effectivePrecedingChar(client: Any?) -> Character? {
        if let textInput = resolveClient(client) as? IMKTextInput {
            if avoidsSurroundingTextQueries(client: textInput) {
                return lastCommittedChar
            }
            let selection = textInput.selectedRange()
            if Self.isValidSelectionRange(selection) {
                if selection.location == 0 {
                    if textInput.attributedSubstring(from: NSRange(location: 0, length: 0)) != nil {
                        return nil
                    }
                } else if selection.location > 0 {
                    let len = min(2, selection.location)
                    let start = selection.location - len
                    if let preceding = textInput.attributedSubstring(from: NSRange(location: start, length: len))?.string {
                        return preceding.last
                    }
                    if let knownEnd = committedContextEnd, selection.location != knownEnd {
                        return nil
                    }
                }
            }
        }
        return lastCommittedChar
    }

    private func postSyntheticKey(_ keyCode: UInt16) -> Bool {
        guard CGPreflightPostEventAccess() else { return false }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }

    private func defaultCaretBacktrack() -> Bool {
        postSyntheticKey(123)
    }

    private func defaultCaretAdvance() -> Bool {
        postSyntheticKey(124)
    }

    private func defaultForwardDelete() -> Bool {
        postSyntheticKey(117)
    }

    private static func closingCharForASCII(_ char: Character) -> Character? {
        switch char {
        case ")": return "）"
        case "]": return "】"
        case "}": return "」"
        case ">": return "》"
        case "\"": return "”"
        case "'": return "’"
        default: return nil
        }
    }

    private func shouldOvertypeAutoPairedClose(for char: Character, client: Any?, canUseSynthetic: Bool) -> Character? {
        guard canUseSynthetic,
              let expectedClose = activeAutoPairCloseChar,
              Self.closingCharForASCII(char) == expectedClose else {
            return nil
        }
        if let textInput = resolveClient(client) as? IMKTextInput,
           !avoidsSurroundingTextQueries(client: textInput) {
            let selection = textInput.selectedRange()
            if Self.isValidSelectionRange(selection),
               let nextText = textInput.attributedSubstring(from: NSRange(location: selection.location, length: 1))?.string,
               let nextChar = nextText.first,
               nextChar != expectedClose {
                return nil
            }
        }
        return expectedClose
    }

    private func shouldTriggerPairedForwardDelete(closeChar: Character, client: Any?) -> Bool {
        guard effectivePrecedingChar(client: client) != nil else { return false }
        if let textInput = resolveClient(client) as? IMKTextInput {
            if avoidsSurroundingTextQueries(client: textInput) {
                return true
            }
            let selection = textInput.selectedRange()
            if Self.isValidSelectionRange(selection),
               let nextText = textInput.attributedSubstring(from: NSRange(location: selection.location, length: 1))?.string,
               let nextChar = nextText.first,
               nextChar != closeChar {
                return false
            }
        }
        return true
    }

    private func commitSmartPunctuation(_ char: Character, client: Any?) {
        let targetClient = resolveClient(client)
        lastLearnedCommits.removeAll()
        lastCommittedWordForBigram = nil
        lastLearnedBigram = nil
        lastAutoPairedCloseChar = nil

        guard AetherSettings.shared.usesChinesePunctuation else {
            lastCommitWasSmartPunctuation = false
            commitDirect(text: String(char), client: targetClient)
            return
        }

        let ctx = effectivePrecedingContext(client: targetClient)
        let profile = compatibilityProfile(for: targetClient)
        let canAutoPair = AetherSettings.shared.isAutoPairPunctuationEnabled
            && profile.allowsSyntheticAutoPairEvents
            && (caretBacktrackHandler != nil || CGPreflightPostEventAccess())

        // WeChat-IME-style closing bracket/quote overtype: if we previously auto-paired `（）`/`“”`/etc.
        // and the user types the matching closing key right before the auto-inserted closing char,
        // skip over it instead of emitting a duplicate closing mark.
        if let overtyped = shouldOvertypeAutoPairedClose(
            for: char,
            client: targetClient,
            canUseSynthetic: AetherSettings.shared.isAutoPairPunctuationEnabled
                && profile.allowsSyntheticAutoPairEvents
                && (caretAdvanceHandler != nil || CGPreflightPostEventAccess())
        ) {
            activeAutoPairCloseChar = nil
            lastCommitWasSmartPunctuation = false
            if (caretAdvanceHandler ?? defaultCaretAdvance)() {
                lastCommittedChar = overtyped
                committedContext = String((committedContext + String(overtyped)).suffix(24))
                committedContextEnd = nil
                return
            }
        }

        let output = punctuation.convertWithContext(
            char: char,
            precedingText: ctx,
            autoPairEnabled: canAutoPair
        )

        if output.cursorBackOffset > 0 {
            commitDirect(text: output.text, client: targetClient)
            let backtracked = (caretBacktrackHandler ?? defaultCaretBacktrack)()
            if backtracked {
                lastAutoPairedCloseChar = output.autoPairedCloseChar
                activeAutoPairCloseChar = output.autoPairedCloseChar
                if let opening = output.text.first {
                    lastCommittedChar = opening
                }
                if committedContext.count >= output.cursorBackOffset {
                    committedContext = String(committedContext.dropLast(output.cursorBackOffset))
                }
                committedContextEnd = nil
                lastCommitWasSmartPunctuation = false
            } else {
                lastAutoPairedCloseChar = nil
                activeAutoPairCloseChar = nil
                lastCommitWasSmartPunctuation = false
            }
        } else {
            lastCommitWasSmartPunctuation = true
            commitDirect(text: output.text, client: targetClient)
        }
    }

    private func queryHostCaretRect(client: Any?) -> NSRect? {
        guard let textInput = resolveClient(client) as? IMKTextInput else { return nil }
        var caretRect = NSRect.zero
        _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &caretRect)
        if let normalized = CandidateCaretGeometry.normalizedCaretRect(caretRect) {
            return normalized
        }

        if !avoidsSurroundingTextQueries(client: textInput) {
            let marked = textInput.markedRange()
            let selected = textInput.selectedRange()
            let markedValid = Self.isValidSelectionRange(marked) && marked.length < 10_000_000
            let selectedValid = Self.isValidSelectionRange(selected)

            var candidateLocations: [Int] = []
            if markedValid {
                candidateLocations.append(marked.location)
            }
            if selectedValid && !candidateLocations.contains(selected.location) {
                candidateLocations.append(selected.location)
            }
            if markedValid {
                let markedEnd = NSMaxRange(marked)
                if markedEnd < 10_000_000 && !candidateLocations.contains(markedEnd) {
                    candidateLocations.append(markedEnd)
                }
            }
            for location in candidateLocations {
                let rect = textInput.firstRect(
                    forCharacterRange: NSRange(location: location, length: 0),
                    actualRange: nil
                )
                if let normalized = CandidateCaretGeometry.normalizedCaretRect(rect) {
                    return normalized
                }
            }
        }

        let zeroRect = textInput.firstRect(
            forCharacterRange: NSRange(location: 0, length: 0),
            actualRange: nil
        )
        return CandidateCaretGeometry.normalizedCaretRect(zeroRect)
    }

    private static func displayPinyinWithCursor(
        rawBuffer: String,
        formatted: String,
        cursorOffset: Int,
        scheme: PinyinScheme,
        isVMode: Bool
    ) -> String {
        guard cursorOffset < rawBuffer.count else { return formatted }
        if isVMode || scheme == .wubi86 {
            let clamped = max(0, min(cursorOffset, formatted.count))
            let idx = formatted.index(formatted.startIndex, offsetBy: clamped)
            return String(formatted[..<idx]) + "▏" + String(formatted[idx...])
        }
        if scheme == .full {
            if cursorOffset == 0 { return "▏" + formatted }
            let rawPrefix = String(rawBuffer.prefix(cursorOffset))
            let nonAposTarget = rawPrefix.filter { $0 != "'" }.count
            var nonAposSeen = 0
            var splitIndex = formatted.startIndex
            while splitIndex < formatted.endIndex && nonAposSeen < nonAposTarget {
                if formatted[splitIndex] != "'" {
                    nonAposSeen += 1
                }
                splitIndex = formatted.index(after: splitIndex)
            }
            if rawPrefix.last == "'", splitIndex < formatted.endIndex, formatted[splitIndex] == "'" {
                splitIndex = formatted.index(after: splitIndex)
            }
            return String(formatted[..<splitIndex]) + "▏" + String(formatted[splitIndex...])
        }
        let clamped = max(0, min(cursorOffset, rawBuffer.count))
        let idx = rawBuffer.index(rawBuffer.startIndex, offsetBy: clamped)
        return String(rawBuffer[..<idx]) + "▏" + String(rawBuffer[idx...])
    }

    // MARK: - Candidate Engine & Pagination
    private static func vModeToolboxAction(for buffer: String) -> (tab: ToolboxTab, title: String)? {
        switch buffer.lowercased() {
        case "vjb": return (.clipboard, "打开剪贴板工具箱")
        case "vcy": return (.snippets, "打开常用语工具箱")
        case "vbq": return (.symbols, "打开符号与表情面板")
        default: return nil
        }
    }

    private static func toolboxTab(forActionCandidate candidate: Candidate) -> ToolboxTab? {
        guard candidate.isVMode && candidate.comment == "工具箱" else { return nil }
        switch candidate.text {
        case "打开剪贴板工具箱": return .clipboard
        case "打开常用语工具箱": return .snippets
        case "打开符号与表情面板": return .symbols
        default: return nil
        }
    }

    private func updateCandidates(client: Any?) {
        guard !buffer.isEmpty else {
            resetComposition(client: client)
            return
        }

        // Echo raw input immediately. Refresh only the still-active composition.
        if let warmup = pendingWarmup() {
            let generation = compositionGeneration
            if pendingGeneration != generation {
                pendingGeneration = generation
                warmup.notify(queue: .main) { [weak self, weak client = activeClient] in
                    guard let self, let client, self.activeClient === client,
                          self.pendingGeneration == generation,
                          self.compositionGeneration == generation, !self.buffer.isEmpty else { return }
                    self.updateCandidates(client: client)
                }
            }
            updateClientMarkedText(client: client)
            return
        }
        pendingGeneration = nil

        if isCalculatorComposition && buffer.count > 1 {
            inputMode = .vMode
            if let action = Self.vModeToolboxAction(for: buffer) {
                allCandidates = [Candidate(text: action.title, comment: "工具箱", isVMode: true)]
            } else {
                allCandidates = VModeCalculator.shared.candidates(for: buffer)
            }
            if allCandidates.isEmpty {
                allCandidates = [Candidate(text: buffer, comment: "v模式")]
            }
        } else if isUModeComposition {
            inputMode = .uMode
            allCandidates = UModeChaiziEngine.shared.query(buffer)
            if allCandidates.isEmpty {
                allCandidates = [Candidate(text: buffer, comment: "英", consumedInputLength: buffer.count)]
            }
        } else {
            if inputMode == .vMode || inputMode == .uMode {
                inputMode = .chinese
            }
            allCandidates = DoublePinyin.query(buffer, scheme: compositionScheme, precedingText: compositionContext)
            if compositionScheme != .wubi86, let action = Self.vModeToolboxAction(for: buffer) {
                allCandidates.insert(Candidate(text: action.title, comment: "工具箱", isVMode: true), at: 0)
            }
            let matchedSnippets = QuickSnippetStore.shared.matchedByShortcut(buffer)
            if !matchedSnippets.isEmpty {
                let existingTexts = Set(allCandidates.map(\.text))
                let snippetCandidates = matchedSnippets
                    .filter { !existingTexts.contains($0.content) }
                    .map {
                        Candidate(
                            text: $0.content,
                            comment: "常用语",
                            isVMode: true,
                            consumedInputLength: buffer.count
                        )
                    }
                if !snippetCandidates.isEmpty {
                    let firstEnglishIdx = allCandidates.firstIndex(where: { $0.comment == "英" }) ?? allCandidates.count
                    let insertAt = min(2, firstEnglishIdx)
                    allCandidates.insert(contentsOf: snippetCandidates, at: insertAt)
                }
            }
        }

        if rawBuffer != buffer {
            let preservedRaw = rawBuffer
            allCandidates = allCandidates.map { candidate in
                guard candidate.comment == "英",
                      candidate.text.lowercased() == buffer.lowercased() else { return candidate }
                return Candidate(
                    id: candidate.id,
                    text: preservedRaw,
                    comment: candidate.comment,
                    pinyin: candidate.pinyin,
                    isVMode: candidate.isVMode,
                    isEmoji: candidate.isEmoji,
                    consumedInputLength: candidate.consumedInputLength,
                    rawText: candidate.rawText
                )
            }
        }

        if !isCalculatorComposition && !isUModeComposition && AetherSettings.shared.isTraditionalChineseEnabled {
            allCandidates = ChineseScriptConverter.shared.convertCandidates(allCandidates, toTraditional: true)
        }

        currentPage = 1
        selectedIndexInPage = 0

        updateClientMarkedText(client: client)
        renderPanel(client: client)
    }

    private func candidatesForCurrentPage() -> [Candidate] {
        guard !allCandidates.isEmpty else { return [] }
        let startIndex = (currentPage - 1) * pageSize
        let endIndex = min(startIndex + pageSize, allCandidates.count)
        guard startIndex < endIndex else { return [] }
        return Array(allCandidates[startIndex..<endIndex])
    }

    private var totalPages: Int {
        guard !allCandidates.isEmpty else { return 1 }
        return max(1, Int(ceil(Double(allCandidates.count) / Double(pageSize))))
    }

    private func moveSelection(delta: Int, client: Any?) {
        let pageCandidates = candidatesForCurrentPage()
        guard !pageCandidates.isEmpty else { return }

        var newIdx = selectedIndexInPage + delta
        if newIdx < 0 {
            if currentPage > 1 {
                currentPage -= 1
                selectedIndexInPage = candidatesForCurrentPage().count - 1
            } else {
                newIdx = 0
            }
        } else if newIdx >= pageCandidates.count {
            if currentPage < totalPages {
                currentPage += 1
                selectedIndexInPage = 0
            } else {
                newIdx = pageCandidates.count - 1
            }
        } else {
            selectedIndexInPage = newIdx
        }
        renderPanel(client: client, requeryCaret: false)
    }

    public func toggleViewMode(client: Any? = nil) {
        candidateViewMode = (candidateViewMode == .paging ? .scroll : .paging)
        AetherSettings.shared.defaultViewMode = candidateViewMode
        currentPage = 1
        selectedIndexInPage = 0
        renderPanel(client: client ?? activeClient, requeryCaret: false)
    }

    private func flipPage(delta: Int, client: Any?) {
        let newPage = currentPage + delta
        if newPage >= 1 && newPage <= totalPages {
            currentPage = newPage
            selectedIndexInPage = 0
            renderPanel(client: client ?? activeClient, requeryCaret: false)
        }
    }

    // MARK: - Committing Text with Pangu Spacing & Partial Selection Support
    private func commitCurrentSelection(client: Any?) {
        let pageCandidates = candidatesForCurrentPage()
        guard !pageCandidates.isEmpty else {
            commitRaw(client: client)
            return
        }
        let selectedCandidate = pageCandidates[min(selectedIndexInPage, pageCandidates.count - 1)]
        commitCandidate(selectedCandidate, client: client)
    }

    private func resolveClient(_ client: Any?) -> Any? {
        client ?? activeClient ?? self.client()
    }

    private func commitWordToChar(useFirst: Bool, client: Any?) -> Bool {
        guard !isUModeComposition else { return false }
        let pageCands = candidatesForCurrentPage()
        guard !pageCands.isEmpty else { return false }
        let idx = min(max(0, selectedIndexInPage), pageCands.count - 1)
        let candidate = pageCands[idx]
        guard candidate.comment != "英",
              !candidate.isEmoji,
              !candidate.isVMode,
              candidate.comment != "常用语",
              candidate.text.count >= 2 else {
            return false
        }

        let extracted = useFirst ? String(candidate.text.first!) : String(candidate.text.last!)
        let targetClient = resolveClient(client)
        let formatted = AetherSettings.shared.isPanguSpacingEnabled
            ? PanguSpacing.shared.formatCommitText(preceding: compositionPrecedingChar, committing: extracted)
            : extracted

        lastLearnedCommits.removeAll()
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil

        if compositionScheme == .full, candidate.canonicalText.count >= 2 {
            let readingSlice = String(buffer.prefix(candidate.consumedInputLength > 0 ? candidate.consumedInputLength : buffer.count))
            let tokens = PinyinEngine.shared.segmentTokens(rawInput: readingSlice)
            if tokens.count == candidate.canonicalText.count,
               let token = useFirst ? tokens.first : tokens.last,
               let canonicalChar = useFirst ? candidate.canonicalText.first : candidate.canonicalText.last {
                let singleReading = token.text
                let singleWord = String(canonicalChar)
                UserLexicon.shared.recordCommit(pinyin: singleReading, word: singleWord)
                lastLearnedCommits.append((pinyin: singleReading, word: singleWord))
            }
        }

        commitDirect(text: formatted, client: targetClient)
        clearState()
        return true
    }

    private func commitCandidate(_ candidate: Candidate, client: Any?) {
        let targetClient = resolveClient(client)

        if candidate.isVMode, let tab = Self.toolboxTab(forActionCandidate: candidate) {
            let anchor = lastCompositionCaretRect ?? queryHostCaretRect(client: targetClient)
            let level = (targetClient as? IMKTextInput)?.windowLevel()
            resetComposition(client: targetClient)
            showToolbox(tab: tab, anchorRect: anchor, clientWindowLevel: level, client: targetClient)
            return
        }

        let consumed = candidate.consumedInputLength
        let isPartial = (consumed > 0 && consumed < buffer.count && !isCalculatorComposition && !isUModeComposition)
        let canonicalWord = candidate.canonicalText

        if isPartial {
            // Partial selection in a multi-syllable input (e.g. picking "今天" from "jintiantianqi"):
            // Accumulate partial composed text and keep remaining pinyin in buffer!
            let consumedPinyin = candidateReading(candidate)
            UserLexicon.shared.recordCommit(pinyin: consumedPinyin, word: canonicalWord)
            lastLearnedCommits = [(pinyin: consumedPinyin, word: canonicalWord)]
            if let prevWord = lastCommittedWordForBigram {
                UserLexicon.shared.recordBigram(prev: prevWord, next: canonicalWord)
                lastLearnedBigram = (prev: prevWord, next: canonicalWord)
            } else {
                lastLearnedBigram = nil
            }
            lastCommittedWordForBigram = canonicalWord
            lastCommitWasSmartPunctuation = false
            lastAutoPairedCloseChar = nil

            let formattedPart = AetherSettings.shared.isPanguSpacingEnabled
                ? PanguSpacing.shared.formatCommitText(preceding: compositionPrecedingChar, committing: candidate.text)
                : candidate.text
            commitDirect(text: formattedPart, client: targetClient)

            compositionContext = PinyinContext.suffix(compositionContext + canonicalWord)
            compositionPrecedingChar = formattedPart.last ?? candidate.text.last
            partialComposedText += canonicalWord
            buffer = String(buffer.dropFirst(consumed))
            rawBuffer = String(rawBuffer.dropFirst(min(consumed, rawBuffer.count)))
            compositionCursor = buffer.count
            compositionGeneration += 1
            lastCompositionCaretRect = nil
            onMainActor { CandidatePanelHolder.resetAnchorIfCreated() }
            updateCandidates(client: targetClient)
            return
        }

        // Full buffer commit
        let fullPinyin = candidateReading(candidate)
        lastLearnedCommits.removeAll()
        lastCommitWasSmartPunctuation = false
        lastAutoPairedCloseChar = nil
        if !isCalculatorComposition && !isUModeComposition && !candidate.isVMode
            && candidate.comment != "英" && !candidate.isEmoji && candidate.comment != "常用语" {
            UserLexicon.shared.recordCommit(pinyin: fullPinyin, word: canonicalWord)
            lastLearnedCommits.append((pinyin: fullPinyin, word: canonicalWord))
            if let prevWord = lastCommittedWordForBigram {
                UserLexicon.shared.recordBigram(prev: prevWord, next: canonicalWord)
                lastLearnedBigram = (prev: prevWord, next: canonicalWord)
            } else {
                lastLearnedBigram = nil
            }
            lastCommittedWordForBigram = canonicalWord
            if !partialComposedText.isEmpty && !originalFullBuffer.isEmpty {
                // Also learn the complete multi-part phrase the user assembled!
                let assembledReading = DoublePinyin.reading(originalFullBuffer, scheme: compositionScheme)
                let assembledWord = partialComposedText + canonicalWord
                UserLexicon.shared.recordCommit(pinyin: assembledReading, word: assembledWord)
                lastLearnedCommits.append((pinyin: assembledReading, word: assembledWord))
                lastCommittedWordForBigram = assembledWord
            }
        } else {
            lastCommittedWordForBigram = nil
            lastLearnedBigram = nil
        }

        let formattedText = AetherSettings.shared.isPanguSpacingEnabled
            ? PanguSpacing.shared.formatCommitText(preceding: compositionPrecedingChar, committing: candidate.text)
            : candidate.text

        commitDirect(text: formattedText, client: targetClient)
        clearState()
    }

    private func commitRaw(client: Any?) {
        let rawText = rawBuffer
        let targetClient = resolveClient(client)
        let formattedText = AetherSettings.shared.isPanguSpacingEnabled
            ? PanguSpacing.shared.formatCommitText(preceding: compositionPrecedingChar, committing: rawText)
            : rawText
        commitDirect(text: formattedText, client: targetClient)
        clearState()
    }

    private func markedAttributedString(for text: String) -> NSAttributedString {
        let utf16Length = (text as NSString).length
        let range = NSRange(location: 0, length: utf16Length)
        var attrs: [NSAttributedString.Key: Any] = [:]
        if server() != nil,
           let tsmAttrs = mark(forStyle: Int(kTSMHiliteSelectedRawText), at: range) as? [NSAttributedString.Key: Any] {
            attrs = tsmAttrs
        }
        if attrs[.underlineStyle] == nil {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return NSAttributedString(string: text, attributes: attrs)
    }

    private func commitDirect(text: String, client: Any?) {
        guard let textInput = resolveClient(client) as? IMKTextInput else { return }
        if text.isEmpty {
            if !buffer.isEmpty {
                textInput.setMarkedText(
                    NSAttributedString(string: ""),
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
            }
            return
        }
        // Per Apple IMKTextInput / NSTextInputClient protocol, insertText with
        // replacementRange (NSNotFound, 0) atomically replaces active marked text.
        // Calling setMarkedText("") beforehand causes hosts such as Microsoft Excel
        // to exit cell edit mode and drop the subsequent insertText payload.
        textInput.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        lastCommittedChar = text.last
        committedContext = String((committedContext + text).suffix(24))
        if avoidsSurroundingTextQueries(client: textInput) {
            committedContextEnd = nil
        } else {
            let selection = textInput.selectedRange()
            committedContextEnd = Self.isValidSelectionRange(selection) && selection.location > 0 && selection.length == 0
                ? selection.location : nil
        }
    }

    private func updateClientMarkedText(client: Any?) {
        guard let textInput = resolveClient(client) as? IMKTextInput else { return }
        let text = rawBuffer
        let clampedCursor = min(max(0, compositionCursor), text.count)
        let cursorUTF16 = (String(text.prefix(clampedCursor)) as NSString).length
        textInput.setMarkedText(
            markedAttributedString(for: text),
            selectionRange: NSRange(location: cursorUTF16, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    public func resetComposition(client: Any?) {
        if let textInput = resolveClient(client) as? IMKTextInput {
            textInput.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
        }
        clearState()
    }

    private func clearState() {
        compositionGeneration += 1
        lastCompositionCaretRect = nil
        cachedCompositionWindowLevel = nil
        compositionPrecedingChar = nil
        compositionContext = ""
        buffer = ""
        rawBuffer = ""
        compositionCursor = 0
        originalFullBuffer = ""
        partialComposedText = ""
        allCandidates.removeAll()
        currentPage = 1
        selectedIndexInPage = 0
        if inputMode == .vMode || inputMode == .uMode {
            inputMode = .chinese
        }

        onMainActor { [weak self] in
            guard let self else { return }
            if Self.currentActive === self || Self.currentActive == nil {
                CandidatePanelHolder.dismissIfCreated()
            }
        }
    }

    // MARK: - Floating Toolbox Panel Integration
    @MainActor
    public static func presentToolbox(tab: ToolboxTab? = nil, copyToPasteboard: Bool = false) {
        if !copyToPasteboard, let active = currentActive, active.activeClient != nil {
            active.openToolbox(tab: tab, client: active.activeClient)
            return
        }
        let panel = ToolboxPanelHolder.shared
        syncToolboxData(into: panel)
        wireClipboardCallbacks(on: panel)
        panel.state.onCommitText = { [weak panel] text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            if AetherSettings.shared.isClipboardHistoryEnabled {
                ClipboardHistoryStore.shared.capturePasteboardIfNeeded(pasteboard)
            }
            StatusHUDHolder.shared.show(badge: "已复制", title: "已复制到剪贴板", isAccent: true, anchorRect: nil, clientWindowLevel: nil)
            panel?.dismiss()
        }
        panel.show(tab: tab, anchorRect: nil, clientWindowLevel: nil)
    }

    public func openToolbox(tab: ToolboxTab? = nil, client: Any? = nil) {
        let targetClient = resolveClient(client)
        let anchor = lastCompositionCaretRect ?? queryHostCaretRect(client: targetClient)
        let level = (targetClient as? IMKTextInput)?.windowLevel()
        showToolbox(tab: tab, anchorRect: anchor, clientWindowLevel: level, client: targetClient)
    }

    private func toggleToolbox(tab: ToolboxTab, client: Any?) {
        if ToolboxPanelHolder.visibleTab == tab {
            onMainActor { ToolboxPanelHolder.dismissIfCreated() }
        } else {
            openToolbox(tab: tab, client: client)
        }
    }

    private func showToolbox(tab: ToolboxTab?, anchorRect: NSRect?, clientWindowLevel: CGWindowLevel?, client: Any?) {
        if let client {
            self.activeClient = client as AnyObject
        }
        let targetClient = resolveClient(client)
        let elevatedOverlay = compatibilityProfile(for: targetClient).usesElevatedOverlayWindowLevel
        onMainActor { [weak self] in
            let panel = ToolboxPanelHolder.shared
            Self.syncToolboxData(into: panel)
            Self.wireClipboardCallbacks(on: panel)
            panel.state.onCommitText = { [weak self, weak panel] text in
                guard let self else { return }
                let targetClient = self.resolveClient(self.activeClient)
                let isSnippets = panel?.state.activeTab == .snippets
                let textToCommit: String
                if isSnippets && AetherSettings.shared.isPanguSpacingEnabled {
                    let preceding = self.effectivePrecedingChar(client: targetClient)
                    textToCommit = PanguSpacing.shared.formatCommitText(preceding: preceding, committing: text)
                } else {
                    textToCommit = text
                }
                self.lastLearnedCommits.removeAll()
                self.lastCommitWasSmartPunctuation = false
                self.lastAutoPairedCloseChar = nil
                self.commitDirect(text: textToCommit, client: targetClient)
                panel?.dismiss()
            }
            panel.show(tab: tab, anchorRect: anchorRect, clientWindowLevel: clientWindowLevel, elevatedOverlay: elevatedOverlay)
        }
    }

    @MainActor
    private static func wireClipboardCallbacks(on panel: ToolboxPanel) {
        panel.state.onPinClipboard = { [weak panel] id in
            ClipboardHistoryStore.shared.togglePin(id: id)
            if let panel { syncToolboxData(into: panel) }
        }
        panel.state.onDeleteClipboard = { [weak panel] id in
            ClipboardHistoryStore.shared.remove(id: id)
            if let panel { syncToolboxData(into: panel) }
        }
        panel.state.onClearClipboard = { [weak panel] in
            ClipboardHistoryStore.shared.clearUnpinned()
            if let panel { syncToolboxData(into: panel) }
        }
        panel.state.onClose = { }
        panel.state.onRefresh = { [weak panel] in
            ClipboardHistoryStore.shared.capturePasteboardIfNeeded(.general)
            if let panel { syncToolboxData(into: panel) }
        }
    }

    @MainActor
    private static func syncToolboxData(into panel: ToolboxPanel) {
        panel.state.snippets = QuickSnippetStore.shared.items.map {
            ToolboxSnippetItem(
                id: $0.id,
                title: $0.title,
                content: $0.content,
                shortcutCode: $0.shortcutCode,
                isPinned: $0.isPinned
            )
        }
        panel.state.clipboardItems = ClipboardHistoryStore.shared.items.map {
            ToolboxClipboardItem(
                id: $0.id,
                text: $0.text,
                copiedAt: $0.copiedAt,
                isPinned: $0.isPinned
            )
        }
    }

    private func handleToolboxKeyEvent(keyCode: UInt16, characters: String?, bareModifiers: NSEvent.ModifierFlags) -> Bool {
        switch keyCode {
        case 53: // Esc
            onMainActor {
                guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                panel.dismiss()
            }
            return true
        case 126: // Up
            onMainActor {
                guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                panel.moveSelection(delta: -1)
            }
            return true
        case 125: // Down
            onMainActor {
                guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                panel.moveSelection(delta: 1)
            }
            return true
        case 48: // Tab -> cycle .snippets / .clipboard / .symbols
            let reverse = (bareModifiers == [.shift]) || (characters == "\u{19}" && bareModifiers.isEmpty)
            guard bareModifiers.isEmpty || bareModifiers == [.shift] else { return false }
            onMainActor {
                guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                let tabs = ToolboxTab.allCases
                let state = panel.state
                if let currentIdx = tabs.firstIndex(of: state.activeTab) {
                    let nextIdx = reverse
                        ? (currentIdx - 1 + tabs.count) % tabs.count
                        : (currentIdx + 1) % tabs.count
                    state.activeTab = tabs[nextIdx]
                    state.selectedIndex = 0
                    if state.activeTab != .symbols {
                        state.onRefresh?()
                    }
                }
            }
            return true
        case 36, 76, 49: // Return / Enter / Space
            guard bareModifiers.isEmpty else { return false }
            onMainActor {
                guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                _ = panel.commitSelected()
            }
            return true
        default:
            if bareModifiers.isEmpty,
               let ch = characters?.first,
               let digit = ch.wholeNumberValue,
               (1...9).contains(digit) {
                onMainActor {
                    guard let panel = ToolboxPanelHolder.visiblePanel else { return }
                    _ = panel.commitNumber(digit)
                }
                return true
            }
            return false
        }
    }

    // MARK: - Caret Positioning & Panel Rendering
    private func renderPanel(client: Any?, requeryCaret: Bool = true) {
        guard !buffer.isEmpty else {
            clearState()
            return
        }

        let liveCaret = (requeryCaret || lastCompositionCaretRect == nil) ? queryHostCaretRect(client: client) : nil
        if CandidateGeometryDiagnostics.enabled, let textInput = resolveClient(client) as? IMKTextInput {
            let marked = textInput.markedRange()
            let selected = textInput.selectedRange()
            var attributesZero = NSRect.zero
            _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &attributesZero)
            var attributesEnd = NSRect.zero
            let markedValid = Self.isValidSelectionRange(marked) && marked.length < 10_000_000
            let location = markedValid ? NSMaxRange(marked) : selected.location
            if location != NSNotFound && location >= 0 && location < 10_000_000 {
                _ = textInput.attributes(forCharacterIndex: location, lineHeightRectangle: &attributesEnd)
            }
            let start = markedValid ? textInput.firstRect(
                forCharacterRange: NSRange(location: marked.location, length: 0), actualRange: nil
            ) : .zero
            CandidateGeometryDiagnostics.record([
                "stage": "client", "bundle": textInput.bundleIdentifier() ?? "unknown",
                "marked": NSStringFromRange(marked), "selected": NSStringFromRange(selected),
                "firstEnd": NSStringFromRect(liveCaret ?? .zero), "firstStart": NSStringFromRect(start),
                "attributesZero": NSStringFromRect(attributesZero), "attributesEnd": NSStringFromRect(attributesEnd)
            ])
        }

        let caretRect: NSRect
        let usedMouseFallback: Bool
        if let anchor = lastCompositionCaretRect {
            if let liveCaret, abs(liveCaret.minY - anchor.minY) >= max(12, anchor.height * 0.6) {
                lastCompositionCaretRect = liveCaret
                caretRect = liveCaret
            } else {
                caretRect = anchor
            }
            usedMouseFallback = false
        } else if let liveCaret {
            lastCompositionCaretRect = liveCaret
            caretRect = liveCaret
            usedMouseFallback = false
        } else {
            caretRect = NSRect(
                x: NSEvent.mouseLocation.x, y: NSEvent.mouseLocation.y, width: 0, height: 22
            )
            usedMouseFallback = true
        }

        let curCandidates = candidatesForCurrentPage()
        let curBuffer = buffer
        let curRawBuffer = rawBuffer
        let baseDisplayPinyin = (inputMode == .vMode || inputMode == .uMode)
            ? curRawBuffer
            : (compositionScheme == .full
                ? PinyinEngine.shared.formatSegmentedPinyin(rawInput: curBuffer)
                : DoublePinyin.reading(curBuffer, scheme: compositionScheme))
        let curDisplayPinyin = Self.displayPinyinWithCursor(
            rawBuffer: curBuffer,
            formatted: baseDisplayPinyin,
            cursorOffset: compositionCursor,
            scheme: compositionScheme,
            isVMode: inputMode == .vMode || inputMode == .uMode
        )
        let curMode = inputMode
        let curViewMode = candidateViewMode
        let curSel = selectedIndexInPage
        let curPage = currentPage
        let curTotal = totalPages
        let resolvedTarget = resolveClient(client)
        let clientWindowLevel: CGWindowLevel?
        if let cachedLevel = cachedCompositionWindowLevel {
            clientWindowLevel = cachedLevel
        } else if let queriedLevel = (resolvedTarget as? IMKTextInput)?.windowLevel() {
            cachedCompositionWindowLevel = queriedLevel
            clientWindowLevel = queriedLevel
        } else {
            clientWindowLevel = nil
        }
        let elevatedOverlay = compatibilityProfile(for: resolvedTarget).usesElevatedOverlayWindowLevel

        onMainActor { [weak self] in
            let panel = CandidatePanelHolder.shared
            panel.state.inputString = curBuffer
            panel.state.displayPinyin = curDisplayPinyin
            panel.state.mode = curMode
            panel.state.viewMode = curViewMode
            panel.state.candidates = curCandidates
            panel.state.selectedIndex = curSel
            panel.state.currentPage = curPage
            panel.state.totalPages = curTotal
            panel.state.onSelectCandidate = { idx in
                guard let self = self else { return }
                let pageCands = self.candidatesForCurrentPage()
                if idx >= 0 && idx < pageCands.count {
                    self.commitCandidate(pageCands[idx], client: self.activeClient)
                }
            }
            panel.state.onCandidateAction = { index, action in
                guard let self else { return }
                let candidates = self.candidatesForCurrentPage()
                guard candidates.indices.contains(index) else { return }
                self.manageCandidate(candidates[index], action: action, client: self.activeClient)
            }
            panel.state.isCandidatePinned = { index in
                guard let self else { return false }
                let candidates = self.candidatesForCurrentPage()
                guard candidates.indices.contains(index) else { return false }
                let candidate = candidates[index]
                return UserLexicon.shared.isPinned(candidate.canonicalText, for: self.candidateReading(candidate))
            }
            panel.state.onToggleViewMode = {
                self?.toggleViewMode(client: self?.activeClient)
            }
            panel.state.onPageDelta = { delta in
                self?.flipPage(delta: delta, client: self?.activeClient)
            }
            panel.show(caretRect: caretRect, clientWindowLevel: clientWindowLevel, elevatedOverlay: elevatedOverlay)
        }

        if usedMouseFallback {
            let expectedGeneration = compositionGeneration
            for delay in [0.02, 0.08] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.buffer.isEmpty, self.compositionGeneration == expectedGeneration,
                          self.lastCompositionCaretRect == nil,
                          let resolvedCaret = self.queryHostCaretRect(client: self.activeClient) else { return }
                    self.lastCompositionCaretRect = resolvedCaret
                    let resolvedTarget = self.resolveClient(self.activeClient)
                    let level = (resolvedTarget as? IMKTextInput)?.windowLevel()
                    let elevated = self.compatibilityProfile(for: resolvedTarget).usesElevatedOverlayWindowLevel
                    MainActor.assumeIsolated {
                        CandidatePanelHolder.shared.resetAnchor()
                        CandidatePanelHolder.shared.show(caretRect: resolvedCaret, clientWindowLevel: level, elevatedOverlay: elevated)
                    }
                }
            }
        }
    }
}
