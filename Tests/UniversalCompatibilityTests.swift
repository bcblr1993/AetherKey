import Foundation
import Testing
import AppKit
import InputMethodKit
@testable import AetherKey

// MARK: - Deterministic Test Helpers & Settings Isolation

/// Captures and restores `AetherSettings.shared` properties so serialized tests never leak global preferences.
private struct SettingsSnapshot {
    let pinyinScheme: PinyinScheme
    let isFourArrowSelectionEnabled: Bool
    let isPanguSpacingEnabled: Bool
    let isSmartPunctuationEnabled: Bool
    let isEnglishPunctuationEnabled: Bool
    let isTraditionalChineseEnabled: Bool
    let isFuzzyPinyinEnabled: Bool
    let isAutoEnglishInTerminalEnabled: Bool
    let isUserLearningEnabled: Bool
    let defaultViewMode: CandidateViewMode
    let candidatePageSize: Int
    let candidateLayoutOrientation: CandidateLayoutOrientation
    let emojiSuggestionStyle: EmojiSuggestionStyle
    let isEnglishMixEnabled: Bool
    let isAutoPairPunctuationEnabled: Bool
    let isCommaPeriodPagingEnabled: Bool
    let isSemicolonSecondCandidateEnabled: Bool
    let bracketKeyBehavior: BracketKeyBehavior
    let shiftSwitchMode: ShiftSwitchMode
    let capsLockSwitchMode: CapsLockSwitchMode
    let switchToEnglishBufferAction: SwitchToEnglishBufferAction
    let customAppDefaultModes: [String: AppDefaultInputMode]

    @MainActor
    static func capture() -> SettingsSnapshot {
        let s = AetherSettings.shared
        return SettingsSnapshot(
            pinyinScheme: s.pinyinScheme,
            isFourArrowSelectionEnabled: s.isFourArrowSelectionEnabled,
            isPanguSpacingEnabled: s.isPanguSpacingEnabled,
            isSmartPunctuationEnabled: s.isSmartPunctuationEnabled,
            isEnglishPunctuationEnabled: s.isEnglishPunctuationEnabled,
            isTraditionalChineseEnabled: s.isTraditionalChineseEnabled,
            isFuzzyPinyinEnabled: s.isFuzzyPinyinEnabled,
            isAutoEnglishInTerminalEnabled: s.isAutoEnglishInTerminalEnabled,
            isUserLearningEnabled: s.isUserLearningEnabled,
            defaultViewMode: s.defaultViewMode,
            candidatePageSize: s.candidatePageSize,
            candidateLayoutOrientation: s.candidateLayoutOrientation,
            emojiSuggestionStyle: s.emojiSuggestionStyle,
            isEnglishMixEnabled: s.isEnglishMixEnabled,
            isAutoPairPunctuationEnabled: s.isAutoPairPunctuationEnabled,
            isCommaPeriodPagingEnabled: s.isCommaPeriodPagingEnabled,
            isSemicolonSecondCandidateEnabled: s.isSemicolonSecondCandidateEnabled,
            bracketKeyBehavior: s.bracketKeyBehavior,
            shiftSwitchMode: s.shiftSwitchMode,
            capsLockSwitchMode: s.capsLockSwitchMode,
            switchToEnglishBufferAction: s.switchToEnglishBufferAction,
            customAppDefaultModes: s.customAppDefaultModes
        )
    }

    @MainActor
    func restore() {
        let s = AetherSettings.shared
        s.pinyinScheme = pinyinScheme
        s.isFourArrowSelectionEnabled = isFourArrowSelectionEnabled
        s.isPanguSpacingEnabled = isPanguSpacingEnabled
        s.isSmartPunctuationEnabled = isSmartPunctuationEnabled
        s.isEnglishPunctuationEnabled = isEnglishPunctuationEnabled
        s.isTraditionalChineseEnabled = isTraditionalChineseEnabled
        s.isFuzzyPinyinEnabled = isFuzzyPinyinEnabled
        s.isAutoEnglishInTerminalEnabled = isAutoEnglishInTerminalEnabled
        s.isUserLearningEnabled = isUserLearningEnabled
        s.defaultViewMode = defaultViewMode
        s.candidatePageSize = candidatePageSize
        s.candidateLayoutOrientation = candidateLayoutOrientation
        s.emojiSuggestionStyle = emojiSuggestionStyle
        s.isEnglishMixEnabled = isEnglishMixEnabled
        s.isAutoPairPunctuationEnabled = isAutoPairPunctuationEnabled
        s.isCommaPeriodPagingEnabled = isCommaPeriodPagingEnabled
        s.isSemicolonSecondCandidateEnabled = isSemicolonSecondCandidateEnabled
        s.bracketKeyBehavior = bracketKeyBehavior
        s.shiftSwitchMode = shiftSwitchMode
        s.capsLockSwitchMode = capsLockSwitchMode
        s.switchToEnglishBufferAction = switchToEnglishBufferAction
        s.customAppDefaultModes = customAppDefaultModes
    }
}

/// Deterministic SplitMix64 PRNG for reproducible fuzz testing.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }
}

private func makeUniversalFunctionKeyEvent(
    scalar: UInt16,
    keyCode: UInt16 = 0,
    modifiers: NSEvent.ModifierFlags = []
) -> NSEvent {
    let char = UnicodeScalar(scalar).map(String.init) ?? ""
    return makeKeyEvent(char: char, keyCode: keyCode, modifiers: modifiers)
}

@MainActor
private func cleanupSharedPanelsAndPunctuation() {
    CandidatePanelHolder.shared.dismiss()
    ToolboxPanelHolder.shared.dismiss()
    StatusHUDHolder.shared.hideImmediately()
    SmartPunctuation.shared.resetState()
}

@MainActor
private func applyBaselineChineseDefaults() {
    let s = AetherSettings.shared
    s.pinyinScheme = .full
    s.isFourArrowSelectionEnabled = false
    s.isPanguSpacingEnabled = false
    s.isSmartPunctuationEnabled = true
    s.isEnglishPunctuationEnabled = false
    s.isTraditionalChineseEnabled = false
    s.isFuzzyPinyinEnabled = false
    s.isAutoEnglishInTerminalEnabled = true
    s.isUserLearningEnabled = true
    s.defaultViewMode = .paging
    s.candidatePageSize = 5
    s.candidateLayoutOrientation = .horizontal
    s.emojiSuggestionStyle = .smartPhrase
    s.isEnglishMixEnabled = true
    s.isAutoPairPunctuationEnabled = false
    s.isCommaPeriodPagingEnabled = false
    s.isSemicolonSecondCandidateEnabled = true
    s.bracketKeyBehavior = .paging
    s.shiftSwitchMode = .both
    s.capsLockSwitchMode = .systemDefault
    s.switchToEnglishBufferAction = .commitRaw
}

@MainActor
private func typeASCII(
    _ text: String,
    controller: AetherInputController,
    client: Any,
    useKeyCodeZero: Bool = false
) {
    let keyMap: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23,
        "6": 22, "7": 26, "8": 28, "9": 25, "0": 29, "=": 24, "-": 27,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, " ": 49
    ]
    for ch in text {
        let lower = Character(ch.lowercased())
        let code = useKeyCodeZero ? 0 : (keyMap[lower] ?? 0)
        let mods: NSEvent.ModifierFlags = ch.isUppercase ? [.shift] : []
        _ = controller.handle(makeKeyEvent(char: String(ch), keyCode: code, modifiers: mods), client: client)
    }
}

@MainActor
private func tapShift(_ controller: AetherInputController, client: Any, keyCode: UInt16 = 56) {
    _ = controller.handle(makeFlagsEvent(modifiers: [.shift], keyCode: keyCode, timestamp: 1.0), client: client)
    _ = controller.handle(makeFlagsEvent(modifiers: [], keyCode: keyCode, timestamp: 1.02), client: client)
}

// MARK: - High-Fidelity Host Simulators

/// Strict Native Cocoa simulator maintaining a UTF-16 document buffer, marked range, and UTF-16 bounds validation.
private final class StrictCocoaHostClient: NSObject, IMKTextInput, @unchecked Sendable {
    var mockBundleIdentifier: String?
    var mockUniqueID: String
    var mockWindowLevel: CGWindowLevel = 0
    private var storage = NSMutableString()
    var cursorUTF16: Int = 0
    var markedString: String = ""
    var markedRangeStartUTF16: Int = NSNotFound
    var markedSelectionUTF16: NSRange = NSRange(location: 0, length: 0)
    var lastReplacementRange: NSRange = NSRange(location: NSNotFound, length: NSNotFound)
    var callLog: [String] = []
    var caretRect: NSRect = NSRect(x: 240, y: 540, width: 1, height: 22)
    var outOfBoundsQueryCount = 0

    init(bundleIdentifier: String = "com.apple.Notes", initialText: String = "") {
        self.mockBundleIdentifier = bundleIdentifier
        self.mockUniqueID = "cocoa-\(UUID().uuidString)"
        self.storage = NSMutableString(string: initialText)
        self.cursorUTF16 = self.storage.length
    }

    var documentText: String { storage as String }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("insertText:\(str)")
        lastReplacementRange = replacementRange

        if replacementRange.location != NSNotFound && replacementRange.location >= 0 {
            let clampedLoc = min(replacementRange.location, storage.length)
            let clampedLen = min(max(0, replacementRange.length), storage.length - clampedLoc)
            storage.replaceCharacters(in: NSRange(location: clampedLoc, length: clampedLen), with: str)
            cursorUTF16 = clampedLoc + (str as NSString).length
        } else if markedRangeStartUTF16 != NSNotFound {
            let markedLen = (markedString as NSString).length
            let clampedLoc = min(markedRangeStartUTF16, storage.length)
            let clampedLen = min(markedLen, storage.length - clampedLoc)
            storage.replaceCharacters(in: NSRange(location: clampedLoc, length: clampedLen), with: str)
            cursorUTF16 = clampedLoc + (str as NSString).length
        } else {
            storage.insert(str, at: min(cursorUTF16, storage.length))
            cursorUTF16 = min(cursorUTF16, storage.length) + (str as NSString).length
        }
        markedString = ""
        markedRangeStartUTF16 = NSNotFound
        markedSelectionUTF16 = NSRange(location: 0, length: 0)
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("setMarkedText:\(str)")
        lastReplacementRange = replacementRange

        if markedRangeStartUTF16 == NSNotFound {
            markedRangeStartUTF16 = min(cursorUTF16, storage.length)
        }
        let prevLen = (markedString as NSString).length
        let clampedLoc = min(markedRangeStartUTF16, storage.length)
        let clampedLen = min(prevLen, storage.length - clampedLoc)
        storage.replaceCharacters(in: NSRange(location: clampedLoc, length: clampedLen), with: str)

        markedString = str
        markedSelectionUTF16 = selectionRange
        if str.isEmpty {
            cursorUTF16 = clampedLoc
            markedRangeStartUTF16 = NSNotFound
        } else {
            cursorUTF16 = clampedLoc + min(max(0, selectionRange.location), (str as NSString).length)
        }
    }

    func selectedRange() -> NSRange {
        if markedRangeStartUTF16 != NSNotFound {
            return NSRange(location: cursorUTF16, length: 0)
        }
        return NSRange(location: cursorUTF16, length: 0)
    }

    func markedRange() -> NSRange {
        guard markedRangeStartUTF16 != NSNotFound, !markedString.isEmpty else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: markedRangeStartUTF16, length: (markedString as NSString).length)
    }

    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              range.location + range.length <= storage.length else {
            outOfBoundsQueryCount += 1
            return nil
        }
        return NSAttributedString(string: storage.substring(with: range))
    }

    func simulateLeftArrowMove() {
        if cursorUTF16 > 0 {
            let range = storage.rangeOfComposedCharacterSequence(at: cursorUTF16 - 1)
            cursorUTF16 = range.location
        }
    }

    func simulateForwardDelete() {
        if cursorUTF16 < storage.length {
            let range = storage.rangeOfComposedCharacterSequence(at: cursorUTF16)
            storage.deleteCharacters(in: range)
        }
    }

    func simulateBackspace() {
        if cursorUTF16 > 0 {
            let range = storage.rangeOfComposedCharacterSequence(at: cursorUTF16 - 1)
            storage.deleteCharacters(in: range)
            cursorUTF16 = range.location
        }
    }

    func length() -> Int { storage.length }
    func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
        lineRect?.pointee = caretRect
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { mockBundleIdentifier }
    func windowLevel() -> CGWindowLevel { mockWindowLevel }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String? { mockUniqueID }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect { caretRect }
}

/// Strict Excel / Numbers / WPS grid-cell simulator that drops commits if `setMarkedText("")` precedes `insertText`
/// or if `selectedRange` / `attributedSubstring` is queried while editing.
private final class SpreadsheetStrictHostClient: NSObject, IMKTextInput, @unchecked Sendable {
    let mockBundleIdentifier: String
    var cellText: String = ""
    var markedText: String = ""
    var isCellEditing = false
    var callLog: [String] = []
    var selectedRangeCallCount = 0
    var attributedSubstringCallCount = 0
    var droppedByPreClearSetMarkedEmpty = false

    init(bundleIdentifier: String) {
        self.mockBundleIdentifier = bundleIdentifier
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("insertText:\(str)")
        if !isCellEditing && callLog.dropLast().last == "setMarkedText:" {
            // Simulates Excel exiting edit mode on empty setMarkedText("") and dropping subsequent insertText.
            droppedByPreClearSetMarkedEmpty = true
            return
        }
        markedText = ""
        cellText += str
        isCellEditing = true
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("setMarkedText:\(str)")
        markedText = str
        if str.isEmpty {
            isCellEditing = false
        } else {
            isCellEditing = true
        }
    }

    func selectedRange() -> NSRange {
        selectedRangeCallCount += 1
        return NSRange(location: NSNotFound, length: 0)
    }

    func markedRange() -> NSRange {
        isCellEditing ? NSRange(location: 0, length: (markedText as NSString).length) : NSRange(location: NSNotFound, length: 0)
    }

    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        attributedSubstringCallCount += 1
        return nil
    }

    func length() -> Int { (cellText as NSString).length }
    func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
        lineRect?.pointee = isCellEditing ? NSRect(x: 340, y: 610, width: 1, height: 18) : .zero
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { mockBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String? { "sheet-\(mockBundleIdentifier)" }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect {
        isCellEditing ? NSRect(x: 340, y: 610, width: 1, height: 18) : .zero
    }
}

/// Electron / Chromium / IM / Collaboration simulator supporting dynamic caret resolution & zero-height rects.
private final class ElectronZeroCaretHostClient: NSObject, IMKTextInput, @unchecked Sendable {
    var mockBundleIdentifier: String
    var insertedText: String = ""
    var markedText: String = ""
    var caretRectProvider: () -> NSRect
    var callLog: [String] = []
    var caretQueryCount: Int = 0

    init(bundleIdentifier: String, caretRectProvider: @escaping () -> NSRect) {
        self.mockBundleIdentifier = bundleIdentifier
        self.caretRectProvider = caretRectProvider
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("insertText:\(str)")
        markedText = ""
        insertedText += str
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        callLog.append("setMarkedText:\(str)")
        markedText = str
    }

    func selectedRange() -> NSRange { NSRange(location: (insertedText as NSString).length, length: 0) }
    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: (insertedText as NSString).length, length: (markedText as NSString).length)
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? { nil }
    func length() -> Int { (insertedText as NSString).length }
    func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
        caretQueryCount += 1
        lineRect?.pointee = caretRectProvider()
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { mockBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String? { "electron-\(mockBundleIdentifier)" }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect {
        caretQueryCount += 1
        return caretRectProvider()
    }
}

/// Terminal emulator simulator returning `NSNotFound` for `selectedRange` and `markedRange`, anchoring only on `firstRect({0,0})`.
private final class TerminalNoRangeHostClient: NSObject, IMKTextInput, @unchecked Sendable {
    let mockBundleIdentifier: String
    var insertedText: String = ""
    var markedText: String = ""
    var terminalCaretRect: NSRect = NSRect(x: 260, y: 420, width: 8, height: 16)
    var firstRectQueriedRanges: [NSRange] = []

    init(bundleIdentifier: String) {
        self.mockBundleIdentifier = bundleIdentifier
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = ""
        insertedText += str
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? { nil }
    func length() -> Int { (insertedText as NSString).length }
    func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
        lineRect?.pointee = .zero
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { mockBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { true }
    func uniqueClientIdentifierString() -> String? { "term-\(mockBundleIdentifier)" }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect {
        firstRectQueriedRanges.append(aRange)
        return aRange.location == 0 ? terminalCaretRect : .zero
    }
}

/// Hostile / Broken custom toolkit (games, SDL, Qt, Canvas) returning pathological ranges and coordinates.
private final class HostileBrokenToolkitClient: NSObject, IMKTextInput, @unchecked Sendable {
    var mockBundleIdentifier: String? = nil
    var brokenSelectedRange: NSRange = NSRange(location: -1, length: 0)
    var brokenMarkedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    var brokenRect: NSRect = .zero
    var insertedText: String = ""
    var markedText: String = ""

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let str = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = ""
        insertedText += str
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func selectedRange() -> NSRange { brokenSelectedRange }
    func markedRange() -> NSRange { brokenMarkedRange }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? { nil }
    func length() -> Int { 0 }
    func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
        lineRect?.pointee = brokenRect
        return nil
    }
    func validAttributesForMarkedText() -> [Any]? { nil }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { mockBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String? { nil }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect { brokenRect }
}

// MARK: - Universal Host Compatibility & Zero-Bug Matrix

@Suite("AetherKey 3.0 Universal Host Compatibility & Zero-Bug Matrix", .serialized)
struct UniversalCompatibilityTests {

    // MARK: 1. Host Category & Compatibility Profile Matrix

    @Test("ContextDetector resolves all 10 HostCategory values with expected capability flags")
    func hostCompatibilityProfileMatrix() {
        let detector = ContextDetector.shared

        let expected: [(String?, HostCategory, Bool, Bool, Bool)] = [
            // (bundleId, category, avoidsSurroundingTextQueries, allowsSyntheticAutoPairEvents, usesElevatedOverlayWindowLevel)
            ("com.apple.Notes", .standardCocoa, false, true, false),
            ("com.apple.TextEdit", .standardCocoa, false, true, false),
            ("com.microsoft.Word", .officeSuite, true, false, false),
            ("com.kingsoft.wpsoffice.mac", .officeSuite, true, false, false),
            ("com.microsoft.Excel", .spreadsheet, true, false, false),
            ("com.apple.iWork.Numbers", .spreadsheet, true, false, false),
            ("com.apple.Terminal", .terminal, true, false, false),
            ("com.googlecode.iterm2", .terminal, true, false, false),
            ("com.mitchellh.ghostty", .terminal, true, false, false),
            ("net.kovidgoyal.kitty", .terminal, true, false, false),
            ("dev.warp.Warp-Stable", .terminal, true, false, false),
            ("com.microsoft.VSCode", .codeEditor, false, false, false),
            ("com.todesktop.230313mzl4w4u92", .codeEditor, false, false, false),
            ("com.jetbrains.intellij", .javaIDE, false, false, false),
            ("com.google.android.studio", .javaIDE, false, false, false),
            ("com.google.Chrome", .browserOrElectron, false, true, false),
            ("com.tencent.xinWeChat", .browserOrElectron, false, false, false),
            ("com.electron.lark", .browserOrElectron, false, false, false),
            ("notion.id", .browserOrElectron, false, false, false),
            ("com.figma.Desktop", .browserOrElectron, false, false, false),
            ("com.apple.Spotlight", .systemOverlay, false, false, true),
            ("com.raycast.macos", .systemOverlay, false, false, true),
            ("com.runningwithcocoa.Alfred", .systemOverlay, false, false, true),
            ("com.apple.ScreenSharing", .remoteDesktopOrVM, true, false, false),
            ("com.microsoft.rdc.macos", .remoteDesktopOrVM, true, false, false),
            ("com.parallels.desktop.console", .remoteDesktopOrVM, true, false, false),
            ("com.utmapp.UTM", .remoteDesktopOrVM, true, false, false),
            ("com.rustdesk.RustDesk", .remoteDesktopOrVM, true, false, false),
            ("com.todesk.mac", .remoteDesktopOrVM, true, false, false),
            ("com.unknown.game.engine", .customToolkitOrUnknown, false, true, false),
            (nil, .customToolkitOrUnknown, false, true, false)
        ]

        var seenCategories = Set<HostCategory>()
        for (bundleId, category, avoidsQueries, allowsAutoPair, elevatedOverlay) in expected {
            let profile = detector.compatibilityProfile(for: bundleId)
            #expect(profile.category == category, "Bundle \(bundleId ?? "<nil>")")
            #expect(profile.avoidsSurroundingTextQueries == avoidsQueries, "Bundle \(bundleId ?? "<nil>")")
            #expect(profile.allowsSyntheticAutoPairEvents == allowsAutoPair, "Bundle \(bundleId ?? "<nil>")")
            #expect(profile.usesElevatedOverlayWindowLevel == elevatedOverlay, "Bundle \(bundleId ?? "<nil>")")
            #expect(profile.prefersZeroRangeCaretFallback == true)
            seenCategories.insert(profile.category)
        }
        #expect(seenCategories == Set(HostCategory.allCases))
    }

    // MARK: 2. Native Cocoa Strict Simulator

    @Test("Simulator 1: Native Cocoa strict UTF-16 buffer, atomic replace, auto-pair + paired Backspace, and Pangu")
    @MainActor
    func nativeCocoaStrictSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isPanguSpacingEnabled = true
        AetherSettings.shared.isAutoPairPunctuationEnabled = true

        // Start with an emoji in the document so UTF-16 length > Swift Character count ("Hi🌞" has UTF-16 len 4, count 3)
        let cocoa = StrictCocoaHostClient(bundleIdentifier: "com.apple.Notes", initialText: "Hi🌞")
        let controller = AetherInputController(server: nil, delegate: nil, client: cocoa)!

        var backtrackCount = 0
        var forwardDeleteCount = 0
        controller.caretBacktrackHandler = {
            backtrackCount += 1
            cocoa.simulateLeftArrowMove()
            return true
        }
        controller.forwardDeleteHandler = {
            forwardDeleteCount += 1
            cocoa.simulateForwardDelete()
            return true
        }

        controller.activateServer(cocoa)

        // 1. Composition after emoji verifies UTF-16 cursor & atomic replacementRange (NSNotFound, 0)
        typeASCII("nihao", controller: controller, client: cocoa)
        #expect(cocoa.markedString == "nihao")
        #expect(cocoa.markedRange() == NSRange(location: 4, length: 5))
        #expect(cocoa.outOfBoundsQueryCount == 0)

        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cocoa))
        #expect(cocoa.documentText == "Hi🌞你好")
        #expect(cocoa.markedString.isEmpty)
        #expect(cocoa.lastReplacementRange == NSRange(location: NSNotFound, length: 0))

        // 2. Pangu spacing between Chinese and uppercase English pass-through
        _ = controller.handle(makeKeyEvent(char: "A", keyCode: 0, modifiers: [.shift]), client: cocoa)
        #expect(cocoa.documentText == "Hi🌞你好 A")

        // 3. Auto-paired punctuation + paired Backspace removes both characters
        #expect(controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: cocoa))
        #expect(backtrackCount == 1)
        #expect(cocoa.documentText == "Hi🌞你好 A（）")
        #expect(cocoa.cursorUTF16 == ("Hi🌞你好 A（" as NSString).length)

        // Immediate Backspace triggers forwardDeleteHandler for matching '）' and host deletes '（'
        #expect(!controller.handle(makeKeyEvent(char: "\u{7F}", keyCode: 51), client: cocoa))
        #expect(forwardDeleteCount == 1)
        cocoa.simulateBackspace()
        #expect(cocoa.documentText == "Hi🌞你好 A")

        // 4. Decimal retention after digit (3.14)
        for (ch, code) in [("3", 20), (".", 47), ("1", 18), ("4", 21)] as [(String, UInt16)] {
            _ = controller.handle(makeKeyEvent(char: ch, keyCode: code), client: cocoa)
            cocoa.insertText(ch, replacementRange: NSRange(location: NSNotFound, length: 0))
            // Notice '.' in Chinese mode is intercepted when buffer is empty!
        }
        // Verify direct decimal via clean Cocoa buffer: pass-through digit + '.' produces half-width "."
        let decimalCocoa = StrictCocoaHostClient(bundleIdentifier: "com.apple.TextEdit", initialText: "3")
        controller.activateServer(decimalCocoa)
        #expect(controller.handle(makeKeyEvent(char: ".", keyCode: 47), client: decimalCocoa))
        #expect(decimalCocoa.documentText == "3.")
        #expect(decimalCocoa.outOfBoundsQueryCount == 0)
    }

    // MARK: 3. Office / WPS / Numbers Spreadsheet Simulator

    @Test("Simulator 2: Excel, Numbers, and WPS avoid surrounding queries, pre-clear setMarkedText, and synthetic left-arrows")
    @MainActor
    func spreadsheetAndOfficeStrictSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isAutoPairPunctuationEnabled = true

        for bundleId in ["com.microsoft.Excel", "com.apple.iWork.Numbers", "com.kingsoft.wpsoffice.mac"] {
            let sheet = SpreadsheetStrictHostClient(bundleIdentifier: bundleId)
            let controller = AetherInputController(server: nil, delegate: nil, client: sheet)!
            var syntheticLeftCount = 0
            var syntheticFwdDelCount = 0
            controller.caretBacktrackHandler = { syntheticLeftCount += 1; return true }
            controller.forwardDeleteHandler = { syntheticFwdDelCount += 1; return true }

            controller.activateServer(sheet)

            // Ready-mode cell composition -> commit without setMarkedText("") before insertText
            typeASCII("nihao", controller: controller, client: sheet)
            #expect(sheet.isCellEditing)
            #expect(sheet.markedText == "nihao")

            #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: sheet))
            #expect(!sheet.droppedByPreClearSetMarkedEmpty, "Pre-clear setMarkedText(\"\") broke \(bundleId)")
            #expect(sheet.cellText == "你好", "Commit failed for \(bundleId)")
            #expect(sheet.markedText.isEmpty)
            #expect(!sheet.callLog.contains("setMarkedText:"))
            #expect(sheet.selectedRangeCallCount == 0)
            #expect(sheet.attributedSubstringCallCount == 0)

            // Opening '(' must NOT emit synthetic left-arrow (no cell navigation jump), even with handler set
            #expect(controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: sheet))
            #expect(sheet.cellText == "你好（")
            #expect(syntheticLeftCount == 0, "Synthetic backtrack must be suppressed in \(bundleId)")

            _ = controller.handle(makeKeyEvent(char: "\u{7F}", keyCode: 51), client: sheet)
            #expect(syntheticFwdDelCount == 0)
            #expect(sheet.selectedRangeCallCount == 0)
            #expect(sheet.attributedSubstringCallCount == 0)
        }
    }

    // MARK: 4. Electron / Chromium / IM / Collaboration Simulator

    @Test("Simulator 3: Electron/IM/Browser normalizes zero-height caret, passes Shift+Return, suppresses IM auto-pair, and keeps EnglishMix deduplicated")
    @MainActor
    func electronAndBrowserSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isAutoPairPunctuationEnabled = true

        // 4a. Caret geometry normalization on zero-height rect (420, 600, 0, 0)
        let normalized = CandidateCaretGeometry.normalizedCaretRect(NSRect(x: 420, y: 600, width: 0, height: 0))
        #expect(normalized == NSRect(x: 420, y: 600, width: 0, height: 20))

        // 4b. Zero-height caret in WeChat keeps panel anchored at x ≈ 420 and suppresses auto-pair synthetic arrow
        let wechat = ElectronZeroCaretHostClient(bundleIdentifier: "com.tencent.xinWeChat") {
            NSRect(x: 420, y: 600, width: 0, height: 0)
        }
        let controller = AetherInputController(server: nil, delegate: nil, client: wechat)!
        var wechatBacktracks = 0
        controller.caretBacktrackHandler = { wechatBacktracks += 1; return true }
        controller.activateServer(wechat)

        typeASCII("nihao", controller: controller, client: wechat)
        #expect(CandidatePanelHolder.shared.state.isVisible)
        let screen = CandidatePanel.targetScreen(for: NSRect(x: 420, y: 600, width: 0, height: 20))?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let expectedX = min(max(420, screen.minX + 8), screen.maxX - CandidatePanelHolder.shared.frame.width - 8)
        #expect(abs(CandidatePanelHolder.shared.frame.minX - expectedX) < 2)

        // Shift+Return with empty buffer passes through untouched; first clear composition with Space
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: wechat))
        #expect(wechat.insertedText == "你好")
        #expect(!controller.handle(makeKeyEvent(char: "\r", keyCode: 36, modifiers: [.shift]), client: wechat))

        // IM / collaboration hosts suppress synthetic auto-pair arrows
        #expect(controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: wechat))
        #expect(wechat.insertedText == "你好（")
        #expect(wechatBacktracks == 0)

        // Chrome (browser) allows auto-pair synthetic arrows
        let chrome = ElectronZeroCaretHostClient(bundleIdentifier: "com.google.Chrome") {
            NSRect(x: 300, y: 500, width: 1, height: 18)
        }
        let chromeController = AetherInputController(server: nil, delegate: nil, client: chrome)!
        var chromeBacktracks = 0
        chromeController.caretBacktrackHandler = { chromeBacktracks += 1; return true }
        chromeController.activateServer(chrome)
        #expect(chromeController.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: chrome))
        #expect(chrome.insertedText == "（）")
        #expect(chromeBacktracks == 1)

        // 4c. EnglishMix casing preservation without duplicate candidate text ("macos" / "iphone" / "github")
        let notion = ElectronZeroCaretHostClient(bundleIdentifier: "notion.id") { NSRect(x: 420, y: 560, width: 1, height: 20) }
        let notionController = AetherInputController(server: nil, delegate: nil, client: notion)!
        notionController.activateServer(notion)

        for (input, expectedText) in [("macos", "macOS"), ("iphone", "iPhone"), ("github", "GitHub")] {
            typeASCII(input, controller: notionController, client: notion)
            let cands = CandidatePanelHolder.shared.state.candidates
            #expect(cands.contains(where: { $0.text == expectedText }), "Missing \(expectedText) for \(input)")
            #expect(Set(cands.map(\.text)).count == cands.count, "Duplicate candidates found for \(input)")
            notionController.resetComposition(client: notion)
        }
    }

    @Test("Simulator 3b: Electron async 0.02s/0.08s caret re-query resolves delayed (0,0) caret without disturbing global settings")
    @MainActor
    func electronAsyncCaretRequery() async throws {
        var dynamicCaret = NSRect.zero
        let feishu = ElectronZeroCaretHostClient(bundleIdentifier: "com.electron.lark") { dynamicCaret }
        let feishuController = AetherInputController(server: nil, delegate: nil, client: feishu)!
        feishuController.activateServer(feishu)
        defer {
            feishuController.resetComposition(client: feishu)
            CandidatePanelHolder.shared.dismiss()
        }

        // Start composition while Electron still reports .zero; do NOT mutate AetherSettings across await
        typeASCII("niha", controller: feishuController, client: feishu)
        let queriesBeforeSleep = feishu.caretQueryCount

        // Host resolves real caret asynchronously; 0.02s/0.08s timers pick it up and cache lastCompositionCaretRect
        let targetOrigin = NSRect(x: 480, y: 520, width: 1, height: 18)
        dynamicCaret = targetOrigin
        try await Task.sleep(for: .milliseconds(120))
        #expect(feishu.caretQueryCount > queriesBeforeSleep)

        // Even if dynamicCaret reverts to .zero, next synchronous keystroke uses the cached resolved caret
        dynamicCaret = .zero
        _ = feishuController.handle(makeKeyEvent(char: "o", keyCode: 31), client: feishu)
        let feishuScreen = CandidatePanel.targetScreen(for: targetOrigin)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let expectedFeishuX = min(max(480, feishuScreen.minX + 8), feishuScreen.maxX - CandidatePanelHolder.shared.frame.width - 8)
        #expect(abs(CandidatePanelHolder.shared.frame.minX - expectedFeishuX) < 2)
    }

    // MARK: 5. Terminal Simulator

    @Test("Simulator 4: Terminal hosts anchor via firstRect({0,0}), pass Option+F/B/D, suppress auto-pair, and support Shift toggle for Chinese commits")
    @MainActor
    func terminalSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isAutoPairPunctuationEnabled = true

        for bundleId in [
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "net.kovidgoyal.kitty",
            "dev.warp.Warp-Stable"
        ] {
            #expect(ContextDetector.shared.isTerminalApp(bundleIdentifier: bundleId))
            #expect(ContextDetector.shared.shouldDefaultToEnglish(bundleIdentifier: bundleId))
        }

        let term = TerminalNoRangeHostClient(bundleIdentifier: "com.mitchellh.ghostty")
        let controller = AetherInputController(server: nil, delegate: nil, client: term)!
        var backtrackCalls = 0
        controller.caretBacktrackHandler = { backtrackCalls += 1; return true }
        controller.activateServer(term)

        // Starts in English mode by default in terminal
        #expect(!controller.handle(makeKeyEvent(char: "g", keyCode: 5), client: term))

        // Option+F / Option+B / Option+D pass through cleanly in English mode
        #expect(!controller.handle(makeKeyEvent(char: "f", keyCode: 3, modifiers: [.option]), client: term))
        #expect(!controller.handle(makeKeyEvent(char: "b", keyCode: 11, modifiers: [.option]), client: term))
        #expect(!controller.handle(makeKeyEvent(char: "d", keyCode: 2, modifiers: [.option]), client: term))

        // Tap Shift to switch to Chinese for a git commit message
        tapShift(controller, client: term)

        // Option+F/B/D also pass through when in Chinese mode with empty buffer
        #expect(!controller.handle(makeKeyEvent(char: "f", keyCode: 3, modifiers: [.option]), client: term))
        #expect(!controller.handle(makeKeyEvent(char: "b", keyCode: 11, modifiers: [.option]), client: term))
        #expect(!controller.handle(makeKeyEvent(char: "d", keyCode: 2, modifiers: [.option]), client: term))

        // Mid-composition Option+F commits raw buffer and returns false to pass through
        typeASCII("git", controller: controller, client: term)
        #expect(!controller.handle(makeKeyEvent(char: "f", keyCode: 3, modifiers: [.option]), client: term))
        #expect(term.insertedText == "git")
        #expect(term.markedText.isEmpty)

        // Auto-pair synthetic left-arrow is suppressed so \x1b[D is never sent to terminal
        #expect(controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: term))
        #expect(term.insertedText == "git（")
        #expect(backtrackCalls == 0)

        // Even with NSNotFound markedRange/selectedRange, typing Chinese anchors via firstRect({0,0})
        term.firstRectQueriedRanges.removeAll()
        typeASCII("xiufubug", controller: controller, client: term)
        #expect(term.firstRectQueriedRanges.contains(NSRange(location: 0, length: 0)))
        #expect(CandidatePanelHolder.shared.state.isVisible)
        let termScreen = CandidatePanel.targetScreen(for: term.terminalCaretRect)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let expectedX = min(max(term.terminalCaretRect.minX, termScreen.minX + 8), termScreen.maxX - CandidatePanelHolder.shared.frame.width - 8)
        #expect(abs(CandidatePanelHolder.shared.frame.minX - expectedX) < 2)

        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: term))
        #expect(term.insertedText.hasSuffix("修复bug") || term.insertedText.contains("修复"))
    }

    // MARK: 6. Java / JetBrains IDE Simulator

    @Test("Simulator 5: JetBrains/Android Studio excluded from isTerminalApp and full inputText + didCommand parity including Toolbox")
    @MainActor
    func javaAndJetBrainsIDESimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isCommaPeriodPagingEnabled = true
        AetherSettings.shared.isSemicolonSecondCandidateEnabled = true

        // JetBrains IDEs are NOT terminals
        #expect(ContextDetector.shared.isTerminalApp(bundleIdentifier: "com.jetbrains.intellij") == false)
        #expect(ContextDetector.shared.isTerminalApp(bundleIdentifier: "com.google.android.studio") == false)
        #expect(ContextDetector.shared.shouldDefaultToEnglish(bundleIdentifier: "com.jetbrains.intellij") == false)

        let idea = MockTextInputClient()
        idea.mockBundleIdentifier = "com.jetbrains.intellij"
        let controller = AetherInputController(server: nil, delegate: nil, client: idea)!
        controller.activateServer(idea)

        // 1. Paging via '-', '=', ',', '.' in pure inputText
        #expect(controller.inputText("shi", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 1)
        #expect(controller.inputText("=", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 2)
        #expect(controller.inputText("-", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 1)
        #expect(controller.inputText(".", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 2)
        #expect(controller.inputText(",", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 1)

        // 2. Semicolon selects 2nd candidate in inputText
        let secondCand = CandidatePanelHolder.shared.state.candidates[1].text
        #expect(controller.inputText(";", client: idea))
        #expect(idea.insertedText == secondCand)
        #expect(idea.markedText.isEmpty)

        // 3. '[' and ']' in both paging and wordToChar modes
        idea.reset()
        AetherSettings.shared.bracketKeyBehavior = .paging
        #expect(controller.inputText("shi", client: idea))
        #expect(controller.inputText("]", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 2)
        #expect(controller.inputText("[", client: idea))
        #expect(CandidatePanelHolder.shared.state.currentPage == 1)
        #expect(controller.didCommand(by: #selector(NSResponder.cancelOperation(_:)), client: idea))

        AetherSettings.shared.bracketKeyBehavior = .wordToChar
        #expect(controller.inputText("nihao", client: idea))
        #expect(CandidatePanelHolder.shared.state.candidates.first?.text == "你好")
        #expect(controller.inputText("[", client: idea))
        #expect(idea.insertedText == "你")
        #expect(idea.markedText.isEmpty)

        idea.reset()
        #expect(controller.inputText("nihao", client: idea))
        #expect(controller.inputText("]", client: idea))
        #expect(idea.insertedText == "好")

        // 4. didCommand navigation & word editing selectors
        idea.reset()
        #expect(controller.inputText("nihaoshijie", client: idea))
        #expect(controller.didCommand(by: #selector(NSResponder.moveWordLeft(_:)), client: idea))
        #expect(CandidatePanelHolder.shared.state.displayPinyin.contains("▏"))
        #expect(controller.didCommand(by: #selector(NSResponder.moveWordRight(_:)), client: idea))
        #expect(!CandidatePanelHolder.shared.state.displayPinyin.contains("▏"))
        #expect(controller.didCommand(by: #selector(NSResponder.moveToBeginningOfDocument(_:)), client: idea))
        #expect(CandidatePanelHolder.shared.state.displayPinyin.hasPrefix("▏"))
        #expect(controller.didCommand(by: #selector(NSResponder.moveToEndOfDocument(_:)), client: idea))
        #expect(!CandidatePanelHolder.shared.state.displayPinyin.contains("▏"))

        #expect(controller.didCommand(by: #selector(NSResponder.scrollPageDown(_:)), client: idea))
        #expect(controller.didCommand(by: #selector(NSResponder.scrollPageUp(_:)), client: idea))
        #expect(controller.didCommand(by: #selector(NSResponder.deleteWordBackward(_:)), client: idea))
        #expect(idea.markedText == "nihaoshi")
        #expect(controller.didCommand(by: #selector(NSResponder.deleteWordBackward(_:)), client: idea))
        #expect(idea.markedText == "nihao")

        #expect(controller.didCommand(by: #selector(NSResponder.insertNewline(_:)), client: idea))
        #expect(idea.insertedText == "nihao")

        // 5. Toolbox keyboard navigation via inputText + didCommand
        idea.reset()
        controller.openToolbox(tab: .symbols, client: idea)
        #expect(ToolboxPanelHolder.shared.state.isVisible)
        #expect(ToolboxPanelHolder.shared.state.activeTab == .symbols)
        #expect(controller.didCommand(by: #selector(NSResponder.moveDown(_:)), client: idea))
        #expect(ToolboxPanelHolder.shared.state.selectedIndex == 1)
        #expect(controller.didCommand(by: #selector(NSResponder.moveUp(_:)), client: idea))
        #expect(ToolboxPanelHolder.shared.state.selectedIndex == 0)
        #expect(controller.didCommand(by: #selector(NSResponder.insertTab(_:)), client: idea))
        #expect(ToolboxPanelHolder.shared.state.activeTab == .snippets)
        #expect(controller.didCommand(by: #selector(NSResponder.insertBacktab(_:)), client: idea))
        #expect(ToolboxPanelHolder.shared.state.activeTab == .symbols)
        #expect(controller.inputText("1", client: idea))
        #expect(!idea.insertedText.isEmpty)
        #expect(!ToolboxPanelHolder.shared.state.isVisible)
    }

    // MARK: 7. System Overlay / Launcher Simulator

    @Test("Simulator 6: System Overlays elevate windowLevel on CandidatePanel, ToolboxPanel, and StatusHUDPanel and re-order on level change")
    @MainActor
    func systemOverlaySimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isAutoPairPunctuationEnabled = true

        let popUpRaw = NSWindow.Level.popUpMenu.rawValue
        let highOverlayLevel = CGWindowLevel(popUpRaw + 50)

        // CandidateCaretGeometry level calculations
        #expect(CandidateCaretGeometry.effectiveWindowLevel(for: 0, elevatedOverlay: false).rawValue == popUpRaw)
        #expect(CandidateCaretGeometry.effectiveWindowLevel(for: 0, elevatedOverlay: true).rawValue == popUpRaw + 1)
        #expect(CandidateCaretGeometry.effectiveWindowLevel(for: highOverlayLevel, elevatedOverlay: true).rawValue == Int(highOverlayLevel) + 1)

        // Show CandidatePanel on normal client, then switch to Spotlight/Raycast elevated overlay while visible (wasVisible re-order)
        let cocoaClient = MockTextInputClient()
        cocoaClient.mockBundleIdentifier = "com.apple.Notes"
        cocoaClient.mockWindowLevel = 0

        let spotlight = MockTextInputClient()
        spotlight.mockBundleIdentifier = "com.apple.Spotlight"
        spotlight.mockWindowLevel = highOverlayLevel

        let controller = AetherInputController(server: nil, delegate: nil, client: cocoaClient)!
        var autoPairBacktracks = 0
        controller.caretBacktrackHandler = { autoPairBacktracks += 1; return true }

        controller.activateServer(cocoaClient)
        typeASCII("nihao", controller: controller, client: cocoaClient)
        #expect(CandidatePanelHolder.shared.state.isVisible)
        #expect(CandidatePanelHolder.shared.level.rawValue == popUpRaw)

        // Direct show on CandidatePanel while already visible transitions level cleanly
        CandidatePanelHolder.shared.show(
            caretRect: NSRect(x: 500, y: 650, width: 1, height: 22),
            clientWindowLevel: highOverlayLevel,
            elevatedOverlay: true
        )
        #expect(CandidatePanelHolder.shared.state.isVisible)
        #expect(CandidatePanelHolder.shared.level.rawValue == Int(highOverlayLevel) + 1)
        #expect(CandidatePanelHolder.shared.alphaValue == 1)

        // Controller driving Spotlight / Raycast / Alfred
        controller.resetComposition(client: cocoaClient)
        for overlayBundle in ["com.apple.Spotlight", "com.raycast.macos", "com.runningwithcocoa.Alfred"] {
            spotlight.mockBundleIdentifier = overlayBundle
            controller.activateServer(spotlight)

            typeASCII("nihao", controller: controller, client: spotlight)
            #expect(CandidatePanelHolder.shared.level.rawValue == Int(highOverlayLevel) + 1)
            #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: spotlight))

            // ToolboxPanel elevates above overlay level and re-orders on levelChanged
            controller.openToolbox(tab: .symbols, client: spotlight)
            #expect(ToolboxPanelHolder.shared.state.isVisible)
            #expect(ToolboxPanelHolder.shared.level.rawValue == Int(highOverlayLevel) + 1)
            ToolboxPanelHolder.shared.show(
                tab: .symbols,
                anchorRect: NSRect(x: 500, y: 650, width: 1, height: 22),
                clientWindowLevel: highOverlayLevel + 10,
                elevatedOverlay: true
            )
            #expect(ToolboxPanelHolder.shared.level.rawValue == Int(highOverlayLevel) + 11)
            #expect(ToolboxPanelHolder.shared.alphaValue == 1)
            ToolboxPanelHolder.shared.dismiss()

            // StatusHUDPanel elevates above overlay level on Shift toggle
            tapShift(controller, client: spotlight)
            #expect(StatusHUDHolder.shared.level.rawValue == Int(highOverlayLevel) + 1)
            tapShift(controller, client: spotlight)

            // Synthetic auto-pair disabled in overlays
            _ = controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: spotlight)
            #expect(autoPairBacktracks == 0)
        }
    }

    // MARK: 8. Remote Desktop & VM Simulator

    @Test("Simulator 7: Remote Desktop / VM handles keyCode==0, keyCode-only, mixed 'a好', Shift/CapsLock quirks, and suppresses auto-pair")
    @MainActor
    func remoteDesktopAndVMSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isAutoPairPunctuationEnabled = true
        AetherSettings.shared.capsLockSwitchMode = .toggleChineseEnglish

        for bundleId in [
            "com.apple.ScreenSharing",
            "com.microsoft.rdc.macos",
            "com.parallels.desktop.console",
            "com.utmapp.UTM",
            "com.rustdesk.RustDesk",
            "com.todesk.mac"
        ] {
            let profile = ContextDetector.shared.compatibilityProfile(for: bundleId)
            #expect(profile.category == .remoteDesktopOrVM, "Bundle \(bundleId)")
            #expect(profile.avoidsSurroundingTextQueries)
            #expect(!profile.allowsSyntheticAutoPairEvents)
        }

        let rdp = MockTextInputClient()
        rdp.mockBundleIdentifier = "com.microsoft.rdc.macos"
        let controller = AetherInputController(server: nil, delegate: nil, client: rdp)!
        var rdpBacktracks = 0
        controller.caretBacktrackHandler = { rdpBacktracks += 1; return true }
        controller.activateServer(rdp)

        // 1. keyCode == 0 Unicode injection
        typeASCII("nihao", controller: controller, client: rdp, useKeyCodeZero: true)
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 0), client: rdp))
        #expect(rdp.insertedText == "你好")

        // 2. characters == "" keyCode-only synthesis ("nihao" + Space)
        rdp.reset()
        for code: UInt16 in [45, 34, 4, 0, 31] {
            #expect(controller.handle(makeKeyEvent(char: "", keyCode: code), client: rdp))
        }
        #expect(rdp.markedText == "nihao")
        #expect(controller.handle(makeKeyEvent(char: "", keyCode: 49), client: rdp))
        #expect(rdp.insertedText == "你好")

        // 3. Mixed string "a好" in inputText commits "啊" and "好" without dropping "好"
        rdp.reset()
        #expect(controller.inputText("a好", client: rdp))
        #expect(rdp.insertedText == "啊好")
        #expect(rdp.markedText.isEmpty)

        // 4. Rapid Shift tap (0ms gap) & CapsLock keyCode==0 quirk
        _ = controller.handle(makeFlagsEvent(modifiers: [.shift], keyCode: 56), client: rdp)
        _ = controller.handle(makeFlagsEvent(modifiers: [], keyCode: 56), client: rdp)
        #expect(!controller.handle(makeKeyEvent(char: "a", keyCode: 0), client: rdp))

        _ = controller.handle(makeFlagsEvent(modifiers: [.capsLock], keyCode: 0), client: rdp)
        #expect(controller.handle(makeKeyEvent(char: "n", keyCode: 45), client: rdp))
        controller.resetComposition(client: rdp)

        // 5. Auto-pair synthetic arrow suppressed
        #expect(controller.handle(makeKeyEvent(char: "(", keyCode: 25, modifiers: [.shift]), client: rdp))
        #expect(rdpBacktracks == 0)
        #expect(rdp.selectedRangeCallCount == 0)
        #expect(rdp.attributedSubstringCallCount == 0)
    }

    // MARK: 9. Hostile / Broken Custom Toolkit Simulator

    @Test("Simulator 8: Broken/hostile custom toolkit survives nil bundleId, negative/Int.max ranges, and NaN/Inf/denormal rects")
    @MainActor
    func hostileBrokenToolkitSimulator() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        // CandidateCaretGeometry rejects NaN / Inf / .zero / huge denormal rects
        #expect(CandidateCaretGeometry.normalizedCaretRect(.zero) == nil)
        #expect(CandidateCaretGeometry.normalizedCaretRect(NSRect(x: CGFloat.nan, y: 100, width: 1, height: 20)) == nil)
        #expect(CandidateCaretGeometry.normalizedCaretRect(NSRect(x: CGFloat.infinity, y: 100, width: 1, height: 20)) == nil)
        #expect(CandidateCaretGeometry.normalizedCaretRect(NSRect(x: 1e9, y: 1e9, width: 10, height: 20)) == nil)

        let hostile = HostileBrokenToolkitClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: hostile)!

        // 1. bundleIdentifier == nil with frontmostBundleIdentifierProvider resolving to Excel
        controller.frontmostBundleIdentifierProvider = { "com.microsoft.Excel" }
        controller.activateServer(hostile)
        // Because Excel avoids surrounding queries, broken selectedRange is never even queried during precedingContext
        hostile.brokenSelectedRange = NSRange(location: Int.max, length: 0)
        hostile.brokenRect = NSRect(x: CGFloat.nan, y: CGFloat.infinity, width: 0, height: 0)
        typeASCII("nihao", controller: controller, client: hostile)
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: hostile))
        #expect(hostile.insertedText == "你好")

        // 2. bundleIdentifier == nil without provider, testing negative -1, Int.max, and denormal rects
        hostile.insertedText = ""
        controller.frontmostBundleIdentifierProvider = nil
        controller.activateServer(hostile)

        for (range, rect) in [
            (NSRange(location: -1, length: 0), NSRect.zero),
            (NSRange(location: Int.max, length: 0), NSRect(x: CGFloat.nan, y: CGFloat.nan, width: CGFloat.nan, height: CGFloat.nan)),
            (NSRange(location: NSNotFound, length: 0), NSRect(x: CGFloat.infinity, y: 200, width: 1, height: 18)),
            (NSRange(location: 42, length: 0), NSRect(x: 200_000, y: 200_000, width: 1, height: 18))
        ] {
            hostile.brokenSelectedRange = range
            hostile.brokenRect = rect
            typeASCII("nihao", controller: controller, client: hostile)
            #expect(hostile.markedText == "nihao")
            #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: hostile))
            #expect(hostile.insertedText.hasSuffix("你好"))
            #expect(hostile.markedText.isEmpty)
        }
    }

    // MARK: 10. Secure Event Input Protection

    @Test("Simulator 9: Secure Event Input passes all keys through, hides panel, and learns nothing in UserLexicon")
    @MainActor
    func secureEventInputProtection() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        var isSecure = false
        controller.isSecureEventInputProvider = { isSecure }
        controller.activateServer(client)

        let baselineCount = UserLexicon.shared.selectionCount("测试词条", for: "ceshicitiao")

        // Start composing, then password field activates Secure Event Input
        typeASCII("ni", controller: controller, client: client)
        #expect(CandidatePanelHolder.shared.state.isVisible)

        isSecure = true
        #expect(!controller.handle(makeKeyEvent(char: "h", keyCode: 4), client: client))
        #expect(client.markedText.isEmpty)
        #expect(!CandidatePanelHolder.shared.state.isVisible)

        // All entry points pass through when Secure Event Input is active
        #expect(!controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client))
        #expect(!controller.inputText("ceshicitiao ", client: client))
        #expect(!controller.didCommand(by: #selector(NSResponder.deleteBackward(_:)), client: client))
        #expect(!CandidatePanelHolder.shared.state.isVisible)

        // Committed context was NOT polluted by password characters (if user types '1' in secure mode, '.' later must NOT treat '1' as preceding digit)
        #expect(!controller.handle(makeKeyEvent(char: "1", keyCode: 18), client: client))
        isSecure = false
        #expect(controller.handle(makeKeyEvent(char: ".", keyCode: 47), client: client))
        #expect(client.insertedText == "。")

        #expect(UserLexicon.shared.selectionCount("测试词条", for: "ceshicitiao") == baselineCount)
    }

    // MARK: 11. Zero-Leakage, Function Keys, and Numpad Regressions

    @Test("Zero-leakage during active composition: 0, out-of-range digits, symbols, and PUA F1-F20/Help/Insert")
    @MainActor
    func zeroLeakageAndFunctionKeys() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        // 1. Out-of-range digits 1..9 do not leak into markedText or insertedText
        typeASCII("dia", controller: controller, client: client)
        // Page to the last page where there may be fewer than 9 candidates
        while CandidatePanelHolder.shared.state.currentPage < CandidatePanelHolder.shared.state.totalPages {
            _ = controller.handle(makeKeyEvent(char: "=", keyCode: 24), client: client)
        }
        let pageCount = CandidatePanelHolder.shared.state.candidates.count
        #expect(pageCount >= 1)
        if pageCount < 9 {
            for d in (pageCount + 1)...9 {
                #expect(controller.handle(makeKeyEvent(char: String(d), keyCode: 18), client: client))
                #expect(client.markedText == "dia")
                #expect(client.insertedText.isEmpty)
            }
        }
        controller.resetComposition(client: client)

        // 2. Private-use Function keys (0xF704...0xF726 F1-F20, Insert 0xF727, Help 0xF746) absorbed cleanly without committing
        typeASCII("nihao", controller: controller, client: client)
        for scalar: UInt16 in [0xF704, 0xF708, 0xF70F, 0xF717, 0xF726, 0xF727, 0xF746] {
            #expect(controller.handle(makeUniversalFunctionKeyEvent(scalar: scalar), client: client))
            #expect(client.markedText == "nihao")
            #expect(client.insertedText.isEmpty)
            #expect(CandidatePanelHolder.shared.state.isVisible)
        }
        #expect(controller.inputText(String(UnicodeScalar(0xF704)!), client: client))
        #expect(client.markedText == "nihao")
        #expect(client.insertedText.isEmpty)
        controller.resetComposition(client: client)

        // 3. '0' and special symbols (@, #, %, &, *, +, |, Shift+=) never return false to leak into uncommitted markedText
        let nonLeakingSymbols: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("0", 29, []),
            ("@", 19, [.shift]),
            ("#", 20, [.shift]),
            ("%", 23, [.shift]),
            ("&", 26, [.shift]),
            ("*", 28, [.shift]),
            ("+", 24, [.shift]),
            ("|", 42, [.shift])
        ]
        for (ch, code, mods) in nonLeakingSymbols {
            client.reset()
            typeASCII("nihao", controller: controller, client: client)
            #expect(controller.handle(makeKeyEvent(char: ch, keyCode: code, modifiers: mods), client: client), "Leaked \(ch)")
            #expect(client.markedText.isEmpty, "Marked text not cleared after \(ch)")
            #expect(client.insertedText.hasPrefix("你好"), "Missing committed selection before \(ch)")
            #expect(client.insertedText.count >= 3, "Dropped character \(ch)")
        }
    }

    @Test("Numpad keys stay half-width ASCII in Chinese mode and drive V-Mode calculator")
    @MainActor
    func numpadKeysChineseAndVMode() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        // Empty buffer in Chinese mode: numpad '.' (65), '/' (75), '*', '+', '-', '=', '0'..'9' pass through as half-width
        let emptyNumpad: [(String, UInt16)] = [
            (".", 65), ("/", 75), ("*", 67), ("+", 69), ("-", 78), ("=", 81),
            ("0", 82), ("1", 83), ("2", 84), ("3", 85), ("4", 86),
            ("5", 87), ("6", 88), ("7", 89), ("8", 91), ("9", 92)
        ]
        for (ch, code) in emptyNumpad {
            #expect(!controller.handle(makeKeyEvent(char: ch, keyCode: code), client: client), "Numpad \(ch) (\(code)) should pass through")
        }

        // During Chinese composition: numpad operators commit selection + half-width ASCII
        typeASCII("nihao", controller: controller, client: client)
        #expect(controller.handle(makeKeyEvent(char: ".", keyCode: 65), client: client))
        #expect(client.insertedText == "你好.")
        client.reset()
        typeASCII("nihao", controller: controller, client: client)
        #expect(controller.handle(makeKeyEvent(char: "/", keyCode: 75), client: client))
        #expect(client.insertedText == "你好/")

        // V-Mode calculator via numpad: v1+2*3 -> 7
        client.reset()
        #expect(controller.handle(makeKeyEvent(char: "v", keyCode: 9), client: client))
        for (ch, code) in [("1", 83), ("+", 69), ("2", 84), ("*", 67), ("3", 85)] as [(String, UInt16)] {
            #expect(controller.handle(makeKeyEvent(char: ch, keyCode: code), client: client))
        }
        #expect(CandidatePanelHolder.shared.state.candidates.first?.text == "7")
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client))
        #expect(client.insertedText == "7")
    }

    // MARK: 12. Multi-Controller Isolation, commitComposition Drain, mouseDown, EnglishMix

    @Test("Multi-controller isolation protects active panels and quote pairing while SmartPunctuation.shared.resetState() resets all")
    @MainActor
    func multiControllerConcurrentIsolation() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let clientA = MockTextInputClient()
        clientA.mockBundleIdentifier = "com.apple.Notes"
        let clientB = MockTextInputClient()
        clientB.mockBundleIdentifier = "com.apple.TextEdit"

        let controllerA = AetherInputController(server: nil, delegate: nil, client: clientA)!
        let controllerB = AetherInputController(server: nil, delegate: nil, client: clientB)!

        // B opens quote, A activates/deactivates -> B's quote pairing stays open (“ -> ”)
        controllerB.activateServer(clientB)
        #expect(controllerB.handle(makeKeyEvent(char: "\"", keyCode: 39, modifiers: [.shift]), client: clientB))
        #expect(clientB.insertedText == "“")

        controllerA.activateServer(clientA)
        typeASCII("wo", controller: controllerA, client: clientA)
        controllerA.deactivateServer(clientA)

        // B activates and presents CandidatePanel; stale A deactivating must NOT dismiss B's CandidatePanel or reset B's quote
        controllerB.activateServer(clientB)
        typeASCII("nihao", controller: controllerB, client: clientB)
        #expect(CandidatePanelHolder.shared.state.isVisible)
        controllerA.deactivateServer(clientA)
        #expect(CandidatePanelHolder.shared.state.isVisible)

        #expect(controllerB.handle(makeKeyEvent(char: " ", keyCode: 49), client: clientB))
        #expect(controllerB.handle(makeKeyEvent(char: "\"", keyCode: 39, modifiers: [.shift]), client: clientB))
        #expect(clientB.insertedText == "“你好”")

        // B opens ToolboxPanel; stale A deactivating must NOT dismiss B's ToolboxPanel
        controllerB.openToolbox(tab: .symbols, client: clientB)
        #expect(ToolboxPanelHolder.shared.state.isVisible)
        controllerA.deactivateServer(clientA)
        #expect(ToolboxPanelHolder.shared.state.isVisible)
        ToolboxPanelHolder.shared.dismiss()

        // Global reset epoch resets all controller instances
        #expect(controllerB.handle(makeKeyEvent(char: "\"", keyCode: 39, modifiers: [.shift]), client: clientB))
        #expect(clientB.insertedText.hasSuffix("“"))
        SmartPunctuation.shared.resetState()
        #expect(controllerB.handle(makeKeyEvent(char: "\"", keyCode: 39, modifiers: [.shift]), client: clientB))
        #expect(clientB.insertedText.hasSuffix("“"))
    }

    @Test("commitComposition drains multi-syllable partial-commit compositions completely")
    @MainActor
    func commitCompositionFullDrain() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        // Long mixed-syllable input where first candidate consumes only a prefix (or requires multiple iterations)
        typeASCII("jintiantianqizhenhaowoxiangqugongyuan", controller: controller, client: client)
        #expect(!client.markedText.isEmpty)
        #expect(CandidatePanelHolder.shared.state.isVisible)

        controller.commitComposition(client)
        #expect(client.markedText.isEmpty)
        #expect(!CandidatePanelHolder.shared.state.isVisible)
        #expect(!client.insertedText.isEmpty)

        // Immediately usable for next composition
        client.reset()
        typeASCII("nihao", controller: controller, client: client)
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client))
        #expect(client.insertedText == "你好")
    }

    @Test("mouseDown(onCharacterIndex:) moves cursor inside marked text, clamps out-of-bounds, and returns false when empty")
    @MainActor
    func mouseDownCharacterIndexNavigation() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        var keepTracking = ObjCBool(true)
        #expect(!controller.mouseDown(onCharacterIndex: 0, coordinate: .zero, withModifier: 0, continueTracking: &keepTracking, client: client))

        typeASCII("nhao", controller: controller, client: client)
        #expect(controller.mouseDown(onCharacterIndex: 1, coordinate: .zero, withModifier: 0, continueTracking: &keepTracking, client: client))
        #expect(!keepTracking.boolValue)
        #expect(CandidatePanelHolder.shared.state.displayPinyin.contains("▏"))

        // Typing 'i' at index 1 repairs "nhao" -> "nihao"
        #expect(controller.handle(makeKeyEvent(char: "i", keyCode: 34), client: client))
        #expect(client.markedText == "nihao")

        // Out-of-bounds indices clamp safely to [0, buffer.count]
        #expect(controller.mouseDown(onCharacterIndex: -10, coordinate: .zero, withModifier: 0, continueTracking: &keepTracking, client: client))
        #expect(CandidatePanelHolder.shared.state.displayPinyin.hasPrefix("▏"))
        #expect(controller.mouseDown(onCharacterIndex: 999, coordinate: .zero, withModifier: 0, continueTracking: &keepTracking, client: client))
        #expect(!CandidatePanelHolder.shared.state.displayPinyin.contains("▏"))

        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client))
        #expect(client.insertedText == "你好")
    }

    @Test("EnglishMix casing guard preserves rawBuffer only on exact raw candidate without duplicating suggestions")
    @MainActor
    func englishMixCasingGuard() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let client = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: client)!
        controller.activateServer(client)

        // Typing "iPhone" via lowercase + mid-word uppercase or inputText("iphone") / inputText("maC")
        #expect(controller.inputText("iphone", client: client))
        let iphoneCands = CandidatePanelHolder.shared.state.candidates
        #expect(iphoneCands.contains(where: { $0.text == "iPhone" && $0.comment == "英" }))
        #expect(Set(iphoneCands.map(\.text)).count == iphoneCands.count)
        controller.resetComposition(client: client)

        // Mixed-case rawBuffer ("maC" -> "maC" raw preserved while "Mac" / "mac" suggestions stay intact, no duplicates)
        #expect(controller.inputText("ma", client: client))
        // Append uppercase 'C' via inputText while composing
        #expect(controller.inputText("C", client: client))
        let macCands = CandidatePanelHolder.shared.state.candidates
        #expect(macCands.contains(where: { $0.text == "maC" && $0.comment == "英" }))
        #expect(Set(macCands.map(\.text)).count == macCands.count)
        controller.resetComposition(client: client)
    }

    // MARK: 13. Cross-Host Smoke: 6 Schemes + Traditional + U-mode + V-mode + Toolbox

    @Test("6 schemes + Traditional (⌃⇧F) + U-mode + V-mode + Toolbox cross-host smoke test")
    @MainActor
    func sixSchemesTraditionalUVAndToolboxSmoke() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()

        let schemeInputs: [(PinyinScheme, String, String, String)] = [
            (.full, "com.apple.Notes", "nihao", "你好"),
            (.flypy, "com.apple.TextEdit", "nihc", "你好"),
            (.microsoft, "com.microsoft.Excel", "nihk", "你好"),
            (.zrm, "com.jetbrains.intellij", "nihk", "你好"),
            (.sogou, "com.tencent.xinWeChat", "nihk", "你好"),
            (.wubi86, "com.google.Chrome", "wqvb", "你好")
        ]

        for (scheme, bundleId, input, expected) in schemeInputs {
            AetherSettings.shared.pinyinScheme = scheme
            let client = MockTextInputClient()
            client.mockBundleIdentifier = bundleId
            let controller = AetherInputController(server: nil, delegate: nil, client: client)!
            controller.activateServer(client)

            typeASCII(input, controller: controller, client: client)
            #expect(CandidatePanelHolder.shared.state.candidates.contains(where: { $0.text == expected }), "Scheme \(scheme.rawValue)")
            #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client))
            #expect(!client.insertedText.isEmpty)
        }

        // Traditional Chinese toggle via ⌃⇧F during active composition
        AetherSettings.shared.pinyinScheme = .full
        let cocoa = MockTextInputClient()
        let controller = AetherInputController(server: nil, delegate: nil, client: cocoa)!
        controller.activateServer(cocoa)
        typeASCII("guojia", controller: controller, client: cocoa)
        #expect(CandidatePanelHolder.shared.state.candidates.first?.text == "国家")
        #expect(controller.handle(makeKeyEvent(char: "f", keyCode: 3, modifiers: [.control, .shift]), client: cocoa))
        #expect(AetherSettings.shared.isTraditionalChineseEnabled)
        #expect(CandidatePanelHolder.shared.state.candidates.first?.text == "國家")
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cocoa))
        #expect(cocoa.insertedText == "國家")
        AetherSettings.shared.isTraditionalChineseEnabled = false

        // U-mode chaizi ("uhuohuo" -> "炎")
        cocoa.reset()
        typeASCII("uhuohuo", controller: controller, client: cocoa)
        #expect(CandidatePanelHolder.shared.state.mode == .uMode)
        #expect(CandidatePanelHolder.shared.state.candidates.contains(where: { $0.text == "炎" }))
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cocoa))
        #expect(!cocoa.insertedText.isEmpty)

        // V-mode calculator + date macro + Toolbox shortcut
        cocoa.reset()
        typeASCII("v2*(3+4)", controller: controller, client: cocoa)
        #expect(CandidatePanelHolder.shared.state.mode == .vMode)
        #expect(CandidatePanelHolder.shared.state.candidates.first?.text == "14")
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cocoa))
        #expect(cocoa.insertedText == "14")

        cocoa.reset()
        typeASCII("vjb", controller: controller, client: cocoa)
        #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cocoa))
        #expect(ToolboxPanelHolder.shared.state.isVisible)
        #expect(ToolboxPanelHolder.shared.state.activeTab == .clipboard)
        #expect(controller.handle(makeKeyEvent(char: "\u{1B}", keyCode: 53), client: cocoa))
        #expect(!ToolboxPanelHolder.shared.state.isVisible)
    }

    // MARK: 14. Deterministic Seeded Fuzz / Invariant Stress Test

    @Test("Deterministic seeded 700-step multi-host fuzz test preserves zero-crash, Escape/commitComposition/deactivateServer cleanup, and recovery invariants")
    @MainActor
    func deterministicMultiHostFuzzStressTest() {
        let snapshot = SettingsSnapshot.capture()
        defer {
            cleanupSharedPanelsAndPunctuation()
            snapshot.restore()
        }

        applyBaselineChineseDefaults()
        AetherSettings.shared.isCommaPeriodPagingEnabled = true
        AetherSettings.shared.isSemicolonSecondCandidateEnabled = true

        let cocoa = StrictCocoaHostClient(bundleIdentifier: "com.apple.Notes")
        let excel = SpreadsheetStrictHostClient(bundleIdentifier: "com.microsoft.Excel")
        let terminal = TerminalNoRangeHostClient(bundleIdentifier: "com.apple.Terminal")
        let electron = ElectronZeroCaretHostClient(bundleIdentifier: "com.electron.lark") {
            NSRect(x: 420, y: 600, width: 0, height: 0)
        }
        let idea = MockTextInputClient()
        idea.mockBundleIdentifier = "com.jetbrains.intellij"
        let spotlight = MockTextInputClient()
        spotlight.mockBundleIdentifier = "com.apple.Spotlight"
        spotlight.mockWindowLevel = CGWindowLevel(NSWindow.Level.statusBar.rawValue)
        let broken = HostileBrokenToolkitClient()
        broken.brokenSelectedRange = NSRange(location: -1, length: 0)
        broken.brokenRect = NSRect(x: CGFloat.nan, y: CGFloat.infinity, width: 0, height: 0)

        let hosts: [IMKTextInput] = [cocoa, excel, terminal, electron, idea, spotlight, broken]
        var activeHostIdx = 0
        let controller = AetherInputController(server: nil, delegate: nil, client: cocoa)!
        controller.activateServer(cocoa)

        func activeMarkedText() -> String {
            switch hosts[activeHostIdx] {
            case let c as StrictCocoaHostClient: return c.markedString
            case let e as SpreadsheetStrictHostClient: return e.markedText
            case let t as TerminalNoRangeHostClient: return t.markedText
            case let el as ElectronZeroCaretHostClient: return el.markedText
            case let m as MockTextInputClient: return m.markedText
            case let b as HostileBrokenToolkitClient: return b.markedText
            default: return ""
            }
        }

        func verifyRecovery() {
            let cleanCocoa = StrictCocoaHostClient(bundleIdentifier: "com.apple.TextEdit")
            controller.commitComposition(hosts[activeHostIdx])
            controller.activateServer(cleanCocoa)
            // Ensure Chinese mode if fuzz toggled to English on terminal/random Shift
            if !controller.handle(makeKeyEvent(char: "n", keyCode: 45), client: cleanCocoa) {
                tapShift(controller, client: cleanCocoa)
                _ = controller.handle(makeKeyEvent(char: "n", keyCode: 45), client: cleanCocoa)
            }
            typeASCII("ihao", controller: controller, client: cleanCocoa)
            #expect(controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: cleanCocoa))
            #expect(cleanCocoa.documentText.hasSuffix("你好"))
            #expect(cleanCocoa.markedString.isEmpty)
            #expect(!CandidatePanelHolder.shared.state.isVisible)
            // Re-activate previously active host
            controller.activateServer(hosts[activeHostIdx])
        }

        var rng = SplitMix64(seed: 0xAE74_3000_2026)
        let letters: [(String, UInt16)] = [
            ("a", 0), ("b", 11), ("c", 8), ("d", 2), ("e", 14), ("f", 3), ("g", 5), ("h", 4),
            ("i", 34), ("j", 38), ("k", 40), ("l", 37), ("m", 46), ("n", 45), ("o", 31),
            ("p", 35), ("q", 12), ("r", 15), ("s", 1), ("t", 17), ("u", 32), ("v", 9),
            ("w", 13), ("x", 7), ("y", 16), ("z", 6)
        ]
        let digits: [(String, UInt16)] = [
            ("0", 29), ("1", 18), ("2", 19), ("3", 20), ("4", 21),
            ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25)
        ]
        let puncts: [(String, UInt16, NSEvent.ModifierFlags)] = [
            (",", 43, []), (".", 47, []), ("-", 27, []), ("=", 24, []),
            ("[", 33, []), ("]", 30, []), (";", 41, []), ("'", 39, []),
            ("!", 18, [.shift]), ("?", 44, [.shift]), ("@", 19, [.shift])
        ]
        let selectors: [Selector] = [
            #selector(NSResponder.deleteBackward(_:)),
            #selector(NSResponder.deleteForward(_:)),
            #selector(NSResponder.deleteWordBackward(_:)),
            #selector(NSResponder.moveLeft(_:)),
            #selector(NSResponder.moveRight(_:)),
            #selector(NSResponder.moveWordLeft(_:)),
            #selector(NSResponder.moveWordRight(_:)),
            #selector(NSResponder.moveUp(_:)),
            #selector(NSResponder.moveDown(_:)),
            #selector(NSResponder.moveToBeginningOfDocument(_:)),
            #selector(NSResponder.moveToEndOfDocument(_:)),
            #selector(NSResponder.scrollPageUp(_:)),
            #selector(NSResponder.scrollPageDown(_:))
        ]

        let totalSteps = 700
        for step in 0..<totalSteps {
            let client = hosts[activeHostIdx]
            let action = rng.nextInt(upperBound: 100)

            switch action {
            case 0..<32: // lowercase letter
                let (ch, code) = letters[rng.nextInt(upperBound: letters.count)]
                _ = controller.handle(makeKeyEvent(char: ch, keyCode: code), client: client)
            case 32..<37: // uppercase letter
                let (ch, code) = letters[rng.nextInt(upperBound: letters.count)]
                _ = controller.handle(makeKeyEvent(char: ch.uppercased(), keyCode: code, modifiers: [.shift]), client: client)
            case 37..<45: // digit 0-9
                let (ch, code) = digits[rng.nextInt(upperBound: digits.count)]
                _ = controller.handle(makeKeyEvent(char: ch, keyCode: code), client: client)
            case 45..<55: // punctuation / paging / bracket / semicolon
                let (ch, code, mods) = puncts[rng.nextInt(upperBound: puncts.count)]
                _ = controller.handle(makeKeyEvent(char: ch, keyCode: code, modifiers: mods), client: client)
            case 55..<65: // arrows, Backspace, FwdDelete, Home, End
                let navKeys: [(UInt16, UInt16?)] = [
                    (51, nil), (117, 0xF728), (115, 0xF729), (119, 0xF72B),
                    (123, 0xF702), (124, 0xF703), (125, 0xF701), (126, 0xF700)
                ]
                let (code, scalar) = navKeys[rng.nextInt(upperBound: navKeys.count)]
                if let scalar {
                    _ = controller.handle(makeUniversalFunctionKeyEvent(scalar: scalar, keyCode: code), client: client)
                } else {
                    _ = controller.handle(makeKeyEvent(char: "\u{7F}", keyCode: code), client: client)
                }
            case 65..<72: // Space or Return
                if rng.nextInt(upperBound: 2) == 0 {
                    _ = controller.handle(makeKeyEvent(char: " ", keyCode: 49), client: client)
                } else {
                    _ = controller.handle(makeKeyEvent(char: "\r", keyCode: 36), client: client)
                }
            case 72..<77: // Escape -> must clear markedText and hide panel
                _ = controller.handle(makeKeyEvent(char: "\u{1B}", keyCode: 53), client: client)
                #expect(activeMarkedText().isEmpty, "Step \(step): Escape left non-empty markedText")
                #expect(!CandidatePanelHolder.shared.state.isVisible, "Step \(step): Escape left panel visible")
            case 77..<81: // F1 / F5
                let scalar: UInt16 = rng.nextInt(upperBound: 2) == 0 ? 0xF704 : 0xF708
                _ = controller.handle(makeUniversalFunctionKeyEvent(scalar: scalar), client: client)
            case 81..<85: // Option+letter or Cmd+C
                if rng.nextInt(upperBound: 2) == 0 {
                    let (ch, code) = letters[rng.nextInt(upperBound: letters.count)]
                    _ = controller.handle(makeKeyEvent(char: ch, keyCode: code, modifiers: [.option]), client: client)
                } else {
                    _ = controller.handle(makeKeyEvent(char: "c", keyCode: 8, modifiers: [.command]), client: client)
                }
            case 85..<89: // inputText mixed strings
                let samples = ["ni", "a好", "maC", "nihao "]
                _ = controller.inputText(samples[rng.nextInt(upperBound: samples.count)], client: client)
            case 89..<93: // didCommand
                let sel = selectors[rng.nextInt(upperBound: selectors.count)]
                _ = controller.didCommand(by: sel, client: client)
            case 93..<96: // mouseDown with wide range including negative & large indices
                var keep = ObjCBool(false)
                let idx = rng.nextInt(upperBound: 16) - 3
                _ = controller.mouseDown(onCharacterIndex: idx, coordinate: .zero, withModifier: 0, continueTracking: &keep, client: client)
            case 96..<98: // commitComposition -> must drain completely
                controller.commitComposition(client)
                #expect(activeMarkedText().isEmpty, "Step \(step): commitComposition left non-empty markedText")
                #expect(!CandidatePanelHolder.shared.state.isVisible, "Step \(step): commitComposition left panel visible")
            default: // deactivateServer + activateServer on another host
                controller.deactivateServer(client)
                #expect(activeMarkedText().isEmpty, "Step \(step): deactivateServer left non-empty markedText")
                #expect(!CandidatePanelHolder.shared.state.isVisible, "Step \(step): deactivateServer left panel visible")
                activeHostIdx = rng.nextInt(upperBound: hosts.count)
                controller.activateServer(hosts[activeHostIdx])
            }

            if step > 0 && step % 175 == 0 {
                verifyRecovery()
            }
        }

        // Final invariant check & recovery
        controller.commitComposition(hosts[activeHostIdx])
        #expect(activeMarkedText().isEmpty)
        #expect(!CandidatePanelHolder.shared.state.isVisible)
        verifyRecovery()
    }

    @Test("Cold-start SmartPunctuation().resetState() before shared initialization never deadlocks")
    func coldStartSmartPunctuationResetDoesNotDeadlock() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let smartPunctURL = projectRoot.appendingPathComponent("Sources/AetherKey/Engine/SmartPunctuation.swift")
        #expect(FileManager.default.fileExists(atPath: smartPunctURL.path))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherkey-coldstart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driverURL = tempDir.appendingPathComponent("main.swift")
        let binaryURL = tempDir.appendingPathComponent("coldstart_probe")
        let driverSource = #"""
import Foundation

// Crucially: SmartPunctuation.shared has NEVER been touched yet in this fresh process.
let firstController = SmartPunctuation()
firstController.resetState() // Must not deadlock on dispatch_once -> init() -> globalResetLock

assert(firstController.convert(char: "\"", precedingChar: nil) == "“")
assert(firstController.convert(char: "\"", precedingChar: "a") == "”")
assert(firstController.convert(char: "\"", precedingChar: nil) == "“")

// Now touch SmartPunctuation.shared for the first time and verify epoch propagation still works.
SmartPunctuation.shared.resetState()
assert(firstController.convert(char: "\"", precedingChar: nil) == "“")

// Instance-scoped resetState must NOT reset SmartPunctuation.shared or other controllers.
let secondController = SmartPunctuation()
assert(SmartPunctuation.shared.convert(char: "\"", precedingChar: nil) == "“")
secondController.resetState()
assert(SmartPunctuation.shared.convert(char: "\"", precedingChar: "x") == "”")
print("COLD_START_OK")
"""#
        try driverSource.write(to: driverURL, atomically: true, encoding: .utf8)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        compile.arguments = ["-swift-version", "6", smartPunctURL.path, driverURL.path, "-o", binaryURL.path]
        let compileErr = Pipe()
        compile.standardError = compileErr
        try compile.run()
        compile.waitUntilExit()
        if compile.terminationStatus != 0 {
            let errText = String(data: compileErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            Issue.record("Failed to compile cold-start probe: \(errText)")
            return
        }

        let probe = Process()
        probe.executableURL = binaryURL
        let outPipe = Pipe()
        probe.standardOutput = outPipe
        let exited = DispatchSemaphore(value: 0)
        probe.terminationHandler = { _ in exited.signal() }
        try probe.run()

        let waitResult = exited.wait(timeout: .now() + 5.0)
        if waitResult == .timedOut {
            probe.terminate()
            _ = exited.wait(timeout: .now() + 1.0)
            Issue.record("Cold-start SmartPunctuation().resetState() deadlocked and timed out after 5s")
            return
        }

        #expect(probe.terminationStatus == 0)
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(stdout.contains("COLD_START_OK"))
    }

    @Test("SmartPunctuation concurrent resetState and conversion stress test never deadlocks")
    func smartPunctuationConcurrentStressTest() async {
        SmartPunctuation.shared.resetState()
        defer { SmartPunctuation.shared.resetState() }

        await withTaskGroup(of: Void.self) { group in
            for workerIdx in 0..<8 {
                group.addTask {
                    let local = SmartPunctuation()
                    for iter in 0..<300 {
                        if iter % 15 == 0 {
                            local.resetState()
                        }
                        if workerIdx == 0 && iter % 40 == 0 {
                            SmartPunctuation.shared.resetState()
                        }
                        _ = local.convert(char: "\"", precedingChar: nil)
                        _ = local.convertWithContext(char: "(", precedingText: "中文", autoPairEnabled: iter % 2 == 0)
                        local.rollbackLastQuoteIfNeeded()
                        _ = SmartPunctuation.shared.convert(char: "'", precedingChar: nil)
                    }
                }
            }
        }

        SmartPunctuation.shared.resetState()
        let verifyInstance = SmartPunctuation()
        #expect(verifyInstance.convert(char: "\"", precedingChar: nil) == "“")
    }
}
