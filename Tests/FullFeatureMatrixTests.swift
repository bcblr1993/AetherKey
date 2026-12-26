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

    @Test("All four Double Pinyin schemes inherit live date/time/timestamp and personal bigrams")
    @MainActor
    func allDoublePinyinSchemesParity() {
        let settings = AetherSettings.shared
        settings.resetToDefaults()
        defer { settings.resetToDefaults() }

        // Test live inline date/time across all 4 Double Pinyin layouts
        let schemeLiveChecks: [(scheme: PinyinScheme, code: String, expectedWord: String, expectedComment: String)] = [
            (.flypy, "riqi", "日期", "日期"),
            (.flypy, "uijm", "时间", "时间"),
            (.flypy, "jbtm", "今天", "今天"),
            (.flypy, "xkqi", "星期", "星期"),
            (.microsoft, "riqi", "日期", "日期"),
            (.microsoft, "uijm", "时间", "时间"),
            (.microsoft, "jntm", "今天", "今天"),
            (.microsoft, "x;qi", "星期", "星期"),
            (.zrm, "riqi", "日期", "日期"),
            (.zrm, "uijm", "时间", "时间"),
            (.zrm, "jntm", "今天", "今天"),
            (.zrm, "xyqi", "星期", "星期"),
            (.sogou, "riqi", "日期", "日期"),
            (.sogou, "uijm", "时间", "时间"),
            (.sogou, "jntm", "今天", "今天"),
            (.sogou, "x;qi", "星期", "星期")
        ]

        for item in schemeLiveChecks {
            let results = DoublePinyin.query(item.code, scheme: item.scheme)
            #expect(results.first?.text == item.expectedWord, "\(item.scheme.title) \(item.code) #1 expected \(item.expectedWord), got \(results.prefix(4).map(\.text))")
            #expect(results.contains(where: { $0.isVMode && $0.comment == item.expectedComment }),
                    "\(item.scheme.title) \(item.code) missing live \(item.expectedComment) candidate in \(results.prefix(6).map { "\($0.text)[\($0.comment ?? "")]" })")
        }

        // Disabling inline date/time also suppresses Double Pinyin live candidates
        settings.isInlineDateTimeEnabled = false
        let flypyNoLive = DoublePinyin.query("uijm", scheme: .flypy)
        #expect(flypyNoLive.first?.text == "时间")
        #expect(!flypyNoLive.contains(where: { $0.isVMode }))
        settings.isInlineDateTimeEnabled = true
    }

    @Test("Wubi 86 direct codes, completions, and z-pinyin reverse lookup filter out V-Mode artifacts")
    @MainActor
    func wubi86ComprehensiveVerification() {
        let settings = AetherSettings.shared
        settings.resetToDefaults()
        defer { settings.resetToDefaults() }

        let engine = WubiEngine.shared
        #expect(engine.entryCount > 50_000)
        #expect(engine.characterCount > 5_000)

        // Direct Wubi86 codes
        #expect(engine.query("g").first?.text == "一")
        #expect(engine.query("gggg").first?.text == "王")
        #expect(engine.query("wq").contains(where: { $0.text == "你" }))

        // z-reverse lookup maps pinyin to Wubi codes and excludes VMode date candidates
        let zRiqi = engine.query("zriqi")
        #expect(zRiqi.contains(where: { $0.text == "日期" && ($0.comment?.isEmpty == false) }))
        #expect(!zRiqi.contains(where: { $0.text.contains("年") && $0.text.contains("月") }))
    }

    @Test("Cross-subsystem integration: U-Mode chaizi, Emoji, English mix, Traditional Chinese, SmartPunctuation, PanguSpacing")
    @MainActor
    func crossSubsystemFeatureMatrix() {
        let settings = AetherSettings.shared
        settings.resetToDefaults()
        defer { settings.resetToDefaults() }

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
        #expect(punct.convertWithContext(char: ".", precedingText: "v3.8", autoPairEnabled: true).text == ".")
        #expect(punct.convertWithContext(char: ".", precedingText: "https://aethernative", autoPairEnabled: true).text == ".")
        #expect(punct.convertWithContext(char: ":", precedingText: "12", autoPairEnabled: true).text == ":")
        #expect(punct.convertWithContext(char: ",", precedingText: "3.14", autoPairEnabled: true).text == "，")
        let paired = punct.convertWithContext(char: "(", precedingText: "中文", autoPairEnabled: true)
        #expect(paired.text == "（）" && paired.cursorBackOffset == 1 && paired.autoPairedCloseChar == "）")

        // 5. PanguSpacing
        let pangu = PanguSpacing.shared
        #expect(pangu.spacing("使用AetherKey输入法") == "使用 AetherKey 输入法")
        #expect(pangu.formatCommitText(preceding: "c", committing: "输入法") == " 输入法")
        #expect(pangu.formatCommitText(preceding: "法", committing: "3.8") == " 3.8")
        #expect(pangu.formatCommitText(preceding: "(", committing: "中文") == "中文")

        // 6. Traditional Chinese conversion
        let trad = ChineseScriptConverter.shared.toTraditional("软件开发与网络优化")
        #expect(trad.contains("軟體") || trad.contains("軟") || trad.contains("開發"))
    }

    @Test("Clipboard privacy filter, QuickSnippets CRUD, and Lexicon JSON/TSV backup roundtrip")
    @MainActor
    func clipboardSnippetsAndLexiconRoundtrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherkey-matrix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Clipboard history store recording, search & pin/clear
        let clipboard = ClipboardHistoryStore(storageURL: dir.appendingPathComponent("clipboard.json"))
        clipboard.recordText("今天发布 3.8.0 版本")
        clipboard.recordText("测试第二条剪贴板内容")
        #expect(clipboard.search("3.8.0").first?.text == "今天发布 3.8.0 版本")
        if let firstID = clipboard.items.first?.id {
            clipboard.togglePin(id: firstID)
            clipboard.clearUnpinned()
            #expect(clipboard.items.count == 1)
        }

        // QuickSnippets CRUD & shortcut lookup
        let snippets = QuickSnippetStore(storageURL: dir.appendingPathComponent("snippets.json"))
        let added = snippets.add(title: "邮箱", content: "dev@aethernative.com", shortcutCode: "mail")
        #expect(snippets.matchedByShortcut("mail").first?.content == "dev@aethernative.com")
        #expect(snippets.search("邮箱").first?.id == added.id)

        // Full Lexicon JSON backup/restore including personal bigrams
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
}
