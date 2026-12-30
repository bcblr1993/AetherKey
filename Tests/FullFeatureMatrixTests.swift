import AppKit
import Foundation
import Testing
@testable import AetherKey

@Suite("Full-Feature Verification Matrix (v3.8.0+)", .serialized)
struct FullFeatureMatrixTests {

    @Test("V-Mode unit conversions cover temperature, length, weight, storage, speed, area, and safety guards")
    func vModeUnitConversionsAndMathSafety() {
        let calc = VModeCalculator.shared

        // Temperature (including negative values)
        let c0 = calc.candidates(for: "v0c")
        #expect(c0.contains(where: { $0.text == "32 °F" && $0.isVMode }))
        #expect(c0.contains(where: { $0.text == "273.15 K" && $0.isVMode }))

        let cNeg40 = calc.candidates(for: "v-40c")
        #expect(cNeg40.contains(where: { $0.text == "-40 °F" }))

        let f212 = calc.candidates(for: "v212f")
        #expect(f212.contains(where: { $0.text == "100 °C" }))

        // Length
        let km10 = calc.candidates(for: "v10km")
        #expect(km10.contains(where: { $0.text == "6.21 mi" }))
        #expect(km10.contains(where: { $0.text == "10000 m" }))
        #expect(calc.candidates(for: "v180cm").contains(where: { $0.text == "1.8 m" }))
        #expect(calc.candidates(for: "v10in").contains(where: { $0.text == "25.4 cm" }))
        #expect(calc.candidates(for: "v10ft").contains(where: { $0.text == "3.05 m" }))

        // Weight (non-negative guard)
        let kg10 = calc.candidates(for: "v10kg")
        #expect(kg10.contains(where: { $0.text == "22.05 lb" }))
        #expect(kg10.contains(where: { $0.text == "20 斤" }))
        #expect(calc.candidates(for: "v-5kg").isEmpty)
        #expect(calc.candidates(for: "v500g").contains(where: { $0.text == "0.5 kg" }))
        #expect(calc.candidates(for: "v2jin").contains(where: { $0.text == "1 kg" }))

        // Data storage
        #expect(calc.candidates(for: "v10gb").contains(where: { $0.text == "10240 MB" }))
        #expect(calc.candidates(for: "v1024mb").contains(where: { $0.text == "1 GB" }))
        #expect(calc.candidates(for: "v1tb").contains(where: { $0.text == "1024 GB" }))
        #expect(calc.candidates(for: "v1024kb").contains(where: { $0.text == "1 MB" }))

        // Speed & Area
        #expect(calc.candidates(for: "v100kmh").contains(where: { $0.text == "62.14 mph" }))
        #expect(calc.candidates(for: "v100m2").contains(where: { $0.text == "1076.39 ft²" }))
        #expect(calc.candidates(for: "v100sqm").contains(where: { $0.text == "0.15 亩" }))
        #expect(calc.candidates(for: "v100ft2").contains(where: { $0.text == "9.29 m²" }))

        // Math safety: division by zero, overflow, and deep nested recursion never crash
        #expect(calc.candidates(for: "v1/0").isEmpty)
        #expect(calc.candidates(for: "v10%0").isEmpty)
        #expect(calc.candidates(for: "v10^1000").isEmpty)
        let deepParens = "v" + String(repeating: "(", count: 60) + "1" + String(repeating: ")", count: 60)
        #expect(calc.candidates(for: deepParens).isEmpty)
        let deepPow = "v" + Array(repeating: "2", count: 50).joined(separator: "^")
        #expect(calc.candidates(for: deepPow).isEmpty)

        // Digit selection readiness distinguishes completed units vs extendable units/math
        #expect(VModeCalculator.isReadyForDigitSelection("v10kg", digit: "2"))
        #expect(VModeCalculator.isReadyForDigitSelection("v100m2", digit: "1"))
        #expect(!VModeCalculator.isReadyForDigitSelection("v100m", digit: "2"))
        #expect(!VModeCalculator.isReadyForDigitSelection("v100ft", digit: "2"))
        #expect(!VModeCalculator.isReadyForDigitSelection("v1+2", digit: "3"))
        #expect(VModeCalculator.isReadyForDigitSelection("vdate", digit: "1"))
    }

    @Test("Wubi 86 direct codes, completions, and z-pinyin reverse lookup filter out V-Mode artifacts")
    func wubi86ComprehensiveVerification() {
        let engine = WubiEngine.shared
        #expect(engine.entryCount > 50_000)
        #expect(engine.characterCount > 5_000)

        #expect(engine.query("g").first?.text == "一")
        #expect(engine.query("gggg").first?.text == "王")
        #expect(engine.query("wq").contains(where: { $0.text == "你" }))

        let zRiqi = engine.query("zriqi")
        #expect(zRiqi.contains(where: { $0.text == "日期" && ($0.comment?.isEmpty == false) }))
        #expect(!zRiqi.contains(where: { $0.text.contains("年") && $0.text.contains("月") }))
    }

    @Test("Cross-subsystem integration: U-Mode chaizi, Emoji, English mix, Traditional Chinese, SmartPunctuation, PanguSpacing")
    func crossSubsystemFeatureMatrix() {
        // 1. U-Mode chaizi
        let huoHuo = UModeChaiziEngine.shared.query("uhuohuo")
        #expect(huoHuo.contains(where: { $0.text == "炎" }))
        let muMuMu = UModeChaiziEngine.shared.query("umumumu")
        #expect(muMuMu.contains(where: { $0.text == "森" }))

        // 2. Emoji lexicon
        #expect(!EmojiLexicon.primaryMatches(for: "kaixin").isEmpty)
        #expect(!EmojiLexicon.primaryMatches(for: "爱").isEmpty || !EmojiLexicon.primaryMatches(for: "aixin").isEmpty)

        // 3. English mix & CJK-English phrases
        #expect(EnglishMixEngine.shared.mixedPhraseMatch(for: "bzhan") == "B站")
        #expect(EnglishMixEngine.shared.mixedPhraseMatch(for: "upzhu") == "UP主")
        #expect(EnglishMixEngine.shared.prefixMatches(for: "gith").contains(where: { $0.text == "GitHub" }))

        // 4. SmartPunctuation context protection (versions, decimals, URLs, emails, auto-pairs)
        let punct = SmartPunctuation()
        #expect(punct.convertWithContext(char: ".", precedingText: "v3.9", autoPairEnabled: true).text == ".")
        #expect(punct.convertWithContext(char: ".", precedingText: "https://aethernative", autoPairEnabled: true).text == ".")
        #expect(punct.convertWithContext(char: ":", precedingText: "12", autoPairEnabled: true).text == ":")
        #expect(punct.convertWithContext(char: ",", precedingText: "3.14", autoPairEnabled: true).text == "，")
        let paired = punct.convertWithContext(char: "(", precedingText: "中文", autoPairEnabled: true)
        #expect(paired.text == "（）" && paired.cursorBackOffset == 1 && paired.autoPairedCloseChar == "）")

        // 5. PanguSpacing
        let pangu = PanguSpacing.shared
        #expect(pangu.spacing("使用AetherKey输入法") == "使用 AetherKey 输入法")
        #expect(pangu.formatCommitText(preceding: "c", committing: "输入法") == " 输入法")
        #expect(pangu.formatCommitText(preceding: "法", committing: "3.9") == " 3.9")
        #expect(pangu.formatCommitText(preceding: "(", committing: "中文") == "中文")

        // 6. Traditional Chinese conversion
        let trad = ChineseScriptConverter.shared.toTraditional("软件开发与网络优化")
        #expect(trad.contains("軟體") || trad.contains("軟") || trad.contains("開發"))
    }

    @Test("Clipboard history store, QuickSnippets CRUD, and Lexicon JSON/TSV backup roundtrip")
    func clipboardSnippetsAndLexiconRoundtrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherkey-matrix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clipboard = ClipboardHistoryStore(storageURL: dir.appendingPathComponent("clipboard.json"))
        clipboard.recordText("今天发布 3.9.0 版本")
        clipboard.recordText("测试第二条剪贴板内容")
        #expect(clipboard.search("3.9.0").first?.text == "今天发布 3.9.0 版本")
        if let firstID = clipboard.items.first?.id {
            clipboard.togglePin(id: firstID)
            clipboard.clearUnpinned()
            #expect(clipboard.items.count == 1)
        }

        let snippets = QuickSnippetStore(storageURL: dir.appendingPathComponent("snippets.json"))
        let added = snippets.add(title: "邮箱", content: "dev@aethernative.com", shortcutCode: "mail")
        #expect(snippets.matchedByShortcut("mail").first?.content == "dev@aethernative.com")
        #expect(snippets.search("邮箱").first?.id == added.id)

        let lex1 = UserLexicon(storageURL: dir.appendingPathComponent("lex1.json"), saveDebounceInterval: 0.0)
        lex1.addCustomPhrase(pinyin: "gongsi", phrase: "星云原生科技")
        lex1.recordCommit(pinyin: "bushu", word: "部署")
        lex1.recordCommit(pinyin: "jiqun", word: "集群")
        lex1.recordBigram(prev: "部署", next: "集群")
        lex1.setPinned("星云原生科技", for: "gongsi", pinned: true)
        lex1.forget("公私", for: "gongsi")
        let backupURL = dir.appendingPathComponent("backup.json")
        try lex1.export(to: backupURL)

        let lex2 = UserLexicon(storageURL: dir.appendingPathComponent("lex2.json"), saveDebounceInterval: 0.0)
        _ = try lex2.importFile(from: backupURL, mode: .replace)
        #expect(lex2.allCustomPhrases().contains(where: { $0.phrase == "星云原生科技" }))
        #expect(lex2.isPinned("星云原生科技", for: "gongsi"))
        #expect(lex2.isForgotten("公私", for: "gongsi"))
        #expect(lex2.preferredFollowers(after: "部署") == ["集群"])
    }

    @Test("3.9.0: Corrupted JSON storage files are safely quarantined to .corrupt and recover cleanly")
    func corruptedPersistenceQuarantineAndRecovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherkey-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptPayload = Data("{ truncated json !!!".utf8)

        let lexURL = dir.appendingPathComponent("user_lexicon.json")
        try corruptPayload.write(to: lexURL)
        let lex = UserLexicon(storageURL: lexURL, saveDebounceInterval: 0.0)
        #expect(lex.learnedEntryCount == 0)
        #expect(FileManager.default.fileExists(atPath: lexURL.appendingPathExtension("corrupt").path))
        lex.addCustomPhrase(pinyin: "huifu", phrase: "恢复成功")
        lex.flushPendingWrites()
        let lexReloaded = UserLexicon(storageURL: lexURL, saveDebounceInterval: 0.0)
        #expect(lexReloaded.allCustomPhrases().contains(where: { $0.phrase == "恢复成功" }))

        let snipURL = dir.appendingPathComponent("snippets.json")
        try corruptPayload.write(to: snipURL)
        let snippets = QuickSnippetStore(storageURL: snipURL)
        #expect(snippets.items.isEmpty)
        #expect(FileManager.default.fileExists(atPath: snipURL.appendingPathExtension("corrupt").path))
        _ = snippets.add(title: "测试", content: "恢复内容", shortcutCode: "ok")
        #expect(snippets.items.count == 1)

        let clipURL = dir.appendingPathComponent("clipboard.json")
        try corruptPayload.write(to: clipURL)
        let clip = ClipboardHistoryStore(storageURL: clipURL)
        #expect(clip.items.isEmpty)
        #expect(FileManager.default.fileExists(atPath: clipURL.appendingPathExtension("corrupt").path))
        clip.recordText("恢复后的剪贴板")
        #expect(clip.items.count == 1)
    }

    @Test("3.9.0: Engine query latency SLA benchmark (500 mixed queries stay well within real-time budget)")
    func engineQueryLatencySLABenchmark() {
        let engine = PinyinEngine.shared
        engine.preload()
        let wubi = WubiEngine.shared

        let sampleInputs = [
            "nihao", "weixin", "shurufa", "woquhunan", "woyaoyangezhixing",
            "jintiantianqizhenhao", "nohao", "zhomgguo", "jsj", "yffs",
            "mingtian", "sjc", "github", "gith", "chuangqianmingyueguang"
        ]

        let start = CFAbsoluteTimeGetCurrent()
        var queryCount = 0
        for round in 0..<25 {
            for input in sampleInputs {
                let res = engine.query(rawInput: input)
                #expect(!res.isEmpty)
                queryCount += 1
            }
            _ = DoublePinyin.query(round % 2 == 0 ? "nihc" : "uijm", scheme: .flypy)
            _ = DoublePinyin.query("x;qi", scheme: .microsoft)
            _ = wubi.query(round % 2 == 0 ? "gggg" : "wq")
            _ = VModeCalculator.shared.candidates(for: round % 2 == 0 ? "v100km" : "v(12+34)*5")
            _ = UModeChaiziEngine.shared.query("uhuohuo")
            queryCount += 5
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let avgMs = elapsedMs / Double(queryCount)
        #expect(queryCount == 500)
        #expect(avgMs < 5.0, "Average query latency \(String(format: "%.2f", avgMs)) ms exceeded 5.0 ms SLA (total \(String(format: "%.1f", elapsedMs)) ms for \(queryCount) queries)")
    }

    @Test("Audit Hardening: Cross-app SecureEventInput ownership does not block unrelated foreground typing")
    func crossAppSecureEventInputOwnership() {
        let myPID = getpid()
        // Global secure input disabled -> never blocks
        #expect(!SecureEventInputInspector.isActiveForTargetApp(isGlobalSecureEnabled: false, ownerPID: myPID, targetAppPID: myPID))
        // Global secure input owned by the target foreground app -> blocks safely
        #expect(SecureEventInputInspector.isActiveForTargetApp(isGlobalSecureEnabled: true, ownerPID: myPID, targetAppPID: myPID))
        // Global secure input owned by an unrelated background PID (e.g. Terminal / 1Password / loginwindow) -> does NOT block foreground Chinese typing
        #expect(!SecureEventInputInspector.isActiveForTargetApp(isGlobalSecureEnabled: true, ownerPID: 1, targetAppPID: myPID))
        // Unknown owner PID falls back conservatively to active
        #expect(SecureEventInputInspector.isActiveForTargetApp(isGlobalSecureEnabled: true, ownerPID: nil, targetAppPID: myPID))
    }

    @Test("Audit Hardening: AetherSettings.snapshot supports concurrent off-main reads alongside writes")
    func settingsSnapshotConcurrencySafety() async {
        let suite = "com.aethernative.AetherKey.test.settings-race.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AetherSettings(defaults: defaults)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<200 {
                    settings.syncFolderPath = "/tmp/sync-\(i)"
                    settings.isClipboardHistoryEnabled = (i % 2 == 0)
                    settings.isUserLearningEnabled = (i % 3 != 0)
                    settings.isFuzzyPinyinEnabled = (i % 5 == 0)
                }
            }
            for _ in 0..<6 {
                group.addTask {
                    for _ in 0..<300 {
                        let snap = settings.snapshot
                        _ = snap.syncFolderPath.count
                        _ = snap.isClipboardHistoryEnabled
                        _ = snap.isUserLearningEnabled
                        _ = snap.enabledDomainLexicons
                    }
                }
            }
        }
        #expect(settings.snapshot.syncFolderPath == "/tmp/sync-199")
    }

    @Test("Audit Hardening: Private 0600 file permissions and expanded clipboard sensitive/secret filtering")
    func privatePermissionsAndExpandedClipboardFilters() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherkey-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lexURL = dir.appendingPathComponent("user_lexicon.json")
        let lex = UserLexicon(storageURL: lexURL, saveDebounceInterval: 0.0)
        lex.addCustomPhrase(pinyin: "mimi", phrase: "私有词条")
        lex.flushPendingWrites()

        let snipURL = dir.appendingPathComponent("snippets.json")
        let snippets = QuickSnippetStore(storageURL: snipURL)
        _ = snippets.add(title: "私密", content: "测试内容", shortcutCode: "sm")
        snippets.flushPendingWrites()

        let clipURL = dir.appendingPathComponent("clipboard.json")
        let clip = ClipboardHistoryStore(storageURL: clipURL)
        clip.recordText("普通文本")
        clip.flushPendingWrites()

        for fileURL in [lexURL, snipURL, clipURL] {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            #expect((perms & 0o777) == 0o600, "\(fileURL.lastPathComponent) expected 0600, got \(String(perms, radix: 8))")
        }

        // Expanded pasteboard types (Bitwarden, KeePassXC, Remote Clipboard)
        for identifier in ["com.bitwarden.desktop.secret", "org.keepassxc.concealed", "com.apple.is-remote-clipboard"] {
            let board = NSPasteboard(name: NSPasteboard.Name("aetherkey.sec.\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            board.clearContents()
            board.declareTypes([.string, NSPasteboard.PasteboardType(identifier)], owner: nil)
            board.setString("secret-value", forType: .string)
            #expect(ClipboardHistoryStore.isSensitivePasteboard(board))
        }

        // Heuristic secret detection (PEM private key & API tokens)
        #expect(ClipboardHistoryStore.isLikelySensitiveSecret("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"))
        #expect(ClipboardHistoryStore.isLikelySensitiveSecret("sk-proj-1234567890abcdef1234567890"))
        #expect(ClipboardHistoryStore.isLikelySensitiveSecret("ghp_1234567890abcdef1234567890"))
        #expect(!ClipboardHistoryStore.isLikelySensitiveSecret("今天天气真不错，去公园散步吧"))
    }

    @Test("Audit Hardening: Two-way sync propagates custom phrase and snippet deletions via tombstones")
    func syncPropagatesDeletionsViaTombstones() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherkey-sync-del-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)

        let lexA = UserLexicon(storageURL: root.appendingPathComponent("lexA.json"), saveDebounceInterval: 0.0)
        let snipA = QuickSnippetStore(storageURL: root.appendingPathComponent("snipA.json"))
        let lexB = UserLexicon(storageURL: root.appendingPathComponent("lexB.json"), saveDebounceInterval: 0.0)
        let snipB = QuickSnippetStore(storageURL: root.appendingPathComponent("snipB.json"))

        lexA.addCustomPhrase(pinyin: "shanchu", phrase: "待删短语")
        let addedSnip = snipA.add(title: "待删", content: "要删除的常用语", shortcutCode: "ds")

        let manager = LexiconSyncManager()
        _ = try manager.syncNow(lexicon: lexA, snippets: snipA, folderURL: cloud)
        _ = try manager.syncNow(lexicon: lexB, snippets: snipB, folderURL: cloud)
        #expect(lexB.allCustomPhrases().contains(where: { $0.phrase == "待删短语" }))
        #expect(snipB.items.contains(where: { $0.id == addedSnip.id }))

        // Device A deletes both items and syncs; Device B syncs and must NOT resurrect them.
        lexA.removeCustomPhrase(pinyin: "shanchu", phrase: "待删短语")
        snipA.remove(id: addedSnip.id)
        _ = try manager.syncNow(lexicon: lexA, snippets: snipA, folderURL: cloud)
        _ = try manager.syncNow(lexicon: lexB, snippets: snipB, folderURL: cloud)

        #expect(!lexB.allCustomPhrases().contains(where: { $0.phrase == "待删短语" }))
        #expect(!snipB.items.contains(where: { $0.id == addedSnip.id }))
    }

    @Test("Audit Hardening: DoublePinyin supports English mix candidates and geometry log validates sandbox path")
    func doublePinyinEnglishMixAndGeometryPathValidation() {
        let settings = AetherSettings.shared
        let prevEnglishMix = settings.isEnglishMixEnabled
        defer { settings.isEnglishMixEnabled = prevEnglishMix }
        settings.isEnglishMixEnabled = true

        let okCands = DoublePinyin.query("ok", scheme: .flypy)
        #expect(okCands.contains(where: { $0.text == "OK" && $0.comment == "英" }))
        let bzhanCands = DoublePinyin.query("bzhan", scheme: .microsoft)
        #expect(bzhanCands.contains(where: { $0.text == "B站" }))

        // Geometry diagnostics must reject arbitrary paths outside temp / ~/Library/Logs/AetherKey
        #expect(CandidateGeometryDiagnostics.validatedLogURL(for: "/etc/hosts") == nil)
        #expect(CandidateGeometryDiagnostics.validatedLogURL(for: "/Users/someone/.zshrc") == nil)
        let allowed = FileManager.default.temporaryDirectory.appendingPathComponent("aetherkey-geom.log").path
        #expect(CandidateGeometryDiagnostics.validatedLogURL(for: allowed) != nil)
    }

    @Test("Audit Hardening: Composition length cap, Cmd shortcut cancels without raw leak, and Toolbox live keyboard filter")
    @MainActor
    func controllerCapsAndToolboxLiveFilter() {
        let settings = AetherSettings.shared
        settings.resetToDefaults()
        settings.isClipboardHistoryEnabled = false
        defer {
            ToolboxPanelHolder.dismissIfCreated()
            CandidatePanelHolder.dismissIfCreated()
            settings.resetToDefaults()
        }

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        func keyEvent(_ ch: String, code: UInt16, mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: ch,
                charactersIgnoringModifiers: ch,
                isARepeat: false,
                keyCode: code
            )!
        }

        // 1. Buffer is capped at 96 characters even under runaway key repeats
        for _ in 0..<120 {
            _ = controller.handle(keyEvent("a", code: 0), client: client)
        }
        #expect(client.markedText.count == 96)

        // 2. Pressing Cmd+Z during active composition cancels marked text without polluting document with raw pinyin
        let handled = controller.handle(keyEvent("z", code: 6, mods: [.command]), client: client)
        #expect(!handled)
        #expect(client.markedText.isEmpty)
        #expect(client.insertedText.isEmpty)

        // 3. Toolbox live keyboard filter + Backspace + Left/Right navigation + Esc clears filter first then dismisses
        #expect(controller.handle(keyEvent("e", code: 14, mods: [.control, .shift]), client: client))
        let toolbox = ToolboxPanelHolder.shared
        #expect(toolbox.state.isVisible)
        #expect(toolbox.state.activeTab == .symbols)
        #expect(!toolbox.canBecomeKey) // Non-activating when driven by IMK host

        // Type "arrow" to live-filter symbols
        for ch in "arrow" {
            #expect(controller.handle(keyEvent(String(ch), code: 0), client: client))
        }
        #expect(toolbox.state.searchQuery == "arrow")
        #expect(!toolbox.state.filteredSymbols.isEmpty)

        // Right / Left arrows navigate symbol grid cleanly
        #expect(controller.handle(keyEvent("", code: 124), client: client))
        #expect(toolbox.state.selectedIndex == 1)
        #expect(controller.handle(keyEvent("", code: 123), client: client))
        #expect(toolbox.state.selectedIndex == 0)

        // Backspace edits filter query
        #expect(controller.handle(keyEvent("\u{7F}", code: 51), client: client))
        #expect(toolbox.state.searchQuery == "arro")

        // First Esc clears active filter; second Esc closes toolbox
        #expect(controller.handle(keyEvent("\u{1B}", code: 53), client: client))
        #expect(toolbox.state.searchQuery.isEmpty)
        #expect(toolbox.state.isVisible)
        #expect(controller.handle(keyEvent("\u{1B}", code: 53), client: client))
        #expect(!toolbox.state.isVisible)
    }

    @Test("3.10.1: CandidatePanel and ToolboxPanel dismiss cleanly even under NSModalPanelRunLoopMode")
    @MainActor
    func panelsDismissUnderModalRunLoopMode() {
        let candidatePanel = CandidatePanel()
        candidatePanel.state.inputString = "yisi"
        candidatePanel.state.candidates = [Candidate(text: "意思")]
        candidatePanel.show(caretRect: NSRect(x: 200, y: 200, width: 1, height: 20))
        #expect(candidatePanel.state.isVisible)
        #expect(candidatePanel.isVisible)

        // Dismiss and pump RunLoop strictly in `.modalPanel` mode (where DispatchQueue.main is blocked during NSAlert.runModal)
        candidatePanel.dismiss()
        #expect(!candidatePanel.state.isVisible)
        let deadline = Date().addingTimeInterval(0.25)
        while candidatePanel.isVisible && Date() < deadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        #expect(!candidatePanel.isVisible, "CandidatePanel must orderOut even when RunLoop is stuck in .modalPanel mode")

        // If window somehow remained onscreen while state.isVisible == false, a follow-up dismiss() still orders it out immediately
        candidatePanel.orderFrontRegardless()
        #expect(candidatePanel.isVisible)
        candidatePanel.dismiss()
        #expect(!candidatePanel.isVisible)

        let toolbox = ToolboxPanel()
        toolbox.show(tab: .symbols, anchorRect: NSRect(x: 200, y: 200, width: 1, height: 20))
        #expect(toolbox.isVisible)
        toolbox.dismiss()
        let toolboxDeadline = Date().addingTimeInterval(0.25)
        while toolbox.isVisible && Date() < toolboxDeadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        #expect(!toolbox.isVisible, "ToolboxPanel must orderOut even when RunLoop is stuck in .modalPanel mode")
    }
}
