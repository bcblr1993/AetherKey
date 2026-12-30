import AppKit
import Combine
import Foundation

/// Atomic private-file writer ensuring local user data is written with owner-only (`0600`)
/// permissions inside an owner-only (`0700`) directory, preventing world-readable exposure.
enum SecureFileWriter {
    static func writePrivate(_ data: Data, to url: URL, tightenDirectoryPermissions: Bool = false) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if tightenDirectoryPermissions {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        guard fm.createFile(atPath: tempURL.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return
        }
        do {
            _ = try fm.replaceItemAt(url, withItemAt: tempURL, backupItemName: nil, options: [])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    static func hardenExistingFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// User-defined reusable text snippet with optional quick-trigger shortcut code.
public struct QuickSnippet: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var content: String
    public var shortcutCode: String
    public var isPinned: Bool
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        content: String,
        shortcutCode: String = "",
        isPinned: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.shortcutCode = shortcutCode
        self.isPinned = isPinned
        self.updatedAt = updatedAt
    }
}

/// Recorded clipboard text entry with pin status and capture timestamp.
public struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let copiedAt: Date
    public var isPinned: Bool

    public init(
        id: UUID = UUID(),
        text: String,
        copiedAt: Date = Date(),
        isPinned: Bool = false
    ) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
        self.isPinned = isPinned
    }
}

/// Persistent store for quick snippets / canned phrases (常用语).
public final class QuickSnippetStore: ObservableObject, @unchecked Sendable {
    public static let shared = QuickSnippetStore()

    private static let defaultStorageURL: URL = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("aetherkey-xctest-snippets-\(ProcessInfo.processInfo.processIdentifier).json")
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("AetherKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("snippets.json")
    }()

    private let lock = NSLock()
    private let storageURL: URL
    private let saveQueue = DispatchQueue(label: "com.aethernative.AetherKey.snippets-save", qos: .utility)
    private let persistAsynchronously: Bool
    private var storageItems: [QuickSnippet] = []
    private var deletedIDs: [UUID: Date] = [:]

    public var items: [QuickSnippet] {
        lock.lock()
        defer { lock.unlock() }
        return storageItems
    }

    public var deletedTombstones: [UUID: Date] {
        lock.lock()
        defer { lock.unlock() }
        return deletedIDs
    }

    private func notifyItemsChanged() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? Self.defaultStorageURL
        let env = ProcessInfo.processInfo.environment
        let isTest = env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        self.persistAsynchronously = (storageURL == nil && !isTest)
        loadFromDisk()
    }

    public func flushPendingWrites() {
        saveQueue.sync {}
    }

    @discardableResult
    public func add(
        title: String,
        content: String,
        shortcutCode: String = "",
        isPinned: Bool = false
    ) -> QuickSnippet {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCode = Self.normalizeShortcut(shortcutCode)
        let effectiveTitle = trimmedTitle.isEmpty
            ? String(content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
            : trimmedTitle
        let snippet = QuickSnippet(
            title: effectiveTitle,
            content: content,
            shortcutCode: normalizedCode,
            isPinned: isPinned,
            updatedAt: Date()
        )
        guard !content.isEmpty else { return snippet }

        lock.lock()
        var next = storageItems
        next.append(snippet)
        next = Self.sorted(next)
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
        return snippet
    }

    public func update(_ snippet: QuickSnippet) {
        lock.lock()
        var next = storageItems
        var changed = false
        if let idx = next.firstIndex(where: { $0.id == snippet.id }) {
            var updated = snippet
            updated.title = snippet.title.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.shortcutCode = Self.normalizeShortcut(snippet.shortcutCode)
            updated.updatedAt = Date()
            next[idx] = updated
            next = Self.sorted(next)
            storageItems = next
            persistLocked(next)
            changed = true
        }
        lock.unlock()
        if changed { notifyItemsChanged() }
    }

    public func remove(id: UUID) {
        lock.lock()
        var next = storageItems
        next.removeAll { $0.id == id }
        deletedIDs[id] = Date()
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
    }

    public func togglePin(id: UUID) {
        lock.lock()
        var next = storageItems
        var changed = false
        if let idx = next.firstIndex(where: { $0.id == id }) {
            next[idx].isPinned.toggle()
            next[idx].updatedAt = Date()
            next = Self.sorted(next)
            storageItems = next
            persistLocked(next)
            changed = true
        }
        lock.unlock()
        if changed { notifyItemsChanged() }
    }

    public func search(_ query: String) -> [QuickSnippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let snapshot = storageItems
        lock.unlock()
        guard !trimmed.isEmpty else { return snapshot }
        return snapshot.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.content.localizedCaseInsensitiveContains(trimmed)
                || $0.shortcutCode.localizedCaseInsensitiveContains(trimmed)
        }
    }

    public func matchedByShortcut(_ code: String) -> [QuickSnippet] {
        let normalized = Self.normalizeShortcut(code)
        guard !normalized.isEmpty else { return [] }
        lock.lock()
        let snapshot = storageItems
        lock.unlock()
        return snapshot.filter { !$0.shortcutCode.isEmpty && $0.shortcutCode.lowercased() == normalized }
    }

    public func exportSnippetsData() throws -> Data {
        lock.lock()
        let snapshot = storageItems
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(snapshot)
    }

    @discardableResult
    public func mergeSnippets(_ incoming: [QuickSnippet], incomingTombstones: [UUID: Date] = [:]) -> Int {
        guard !incoming.isEmpty || !incomingTombstones.isEmpty else { return 0 }
        lock.lock()
        var next = storageItems
        var mergedCount = 0

        for (id, deletedAt) in incomingTombstones {
            if let existingDeleted = deletedIDs[id] {
                if deletedAt > existingDeleted {
                    deletedIDs[id] = deletedAt
                }
            } else {
                deletedIDs[id] = deletedAt
            }
        }

        // Apply tombstones to local items that were not updated after deletion.
        let beforeTombstoneCount = next.count
        next.removeAll { item in
            guard let deletedAt = deletedIDs[item.id] else { return false }
            return deletedAt >= item.updatedAt
        }
        if next.count != beforeTombstoneCount {
            mergedCount += beforeTombstoneCount - next.count
        }

        for rawItem in incoming where !rawItem.content.isEmpty {
            if let deletedAt = deletedIDs[rawItem.id], deletedAt >= rawItem.updatedAt {
                continue
            }
            var item = rawItem
            item.shortcutCode = Self.normalizeShortcut(rawItem.shortcutCode)

            if let idx = next.firstIndex(where: { $0.id == item.id }) {
                let existing = next[idx]
                if item.updatedAt > existing.updatedAt {
                    next[idx] = item
                    mergedCount += 1
                } else if item.isPinned && !existing.isPinned {
                    next[idx].isPinned = true
                    mergedCount += 1
                }
            } else if let dupIdx = next.firstIndex(where: {
                $0.content == item.content && $0.shortcutCode == item.shortcutCode
            }) {
                let existing = next[dupIdx]
                var changed = false
                if item.updatedAt > existing.updatedAt {
                    next[dupIdx].title = item.title
                    next[dupIdx].updatedAt = item.updatedAt
                    changed = true
                }
                if item.isPinned && !existing.isPinned {
                    next[dupIdx].isPinned = true
                    changed = true
                }
                if changed { mergedCount += 1 }
            } else {
                next.append(item)
                mergedCount += 1
            }
        }

        next = Self.sorted(next)
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
        return mergedCount
    }

    public func exportTombstonesData() throws -> Data {
        lock.lock()
        let snapshot = deletedIDs
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(snapshot)
    }

    private static func normalizeShortcut(_ code: String) -> String {
        code.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sorted(_ list: [QuickSnippet]) -> [QuickSnippet] {
        list.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func loadFromDisk() {
        SecureFileWriter.hardenExistingFile(at: storageURL)
        guard FileManager.default.fileExists(atPath: storageURL.path),
              let data = try? Data(contentsOf: storageURL),
              !data.isEmpty else {
            return
        }
        guard let decoded = try? JSONDecoder().decode([QuickSnippet].self, from: data) else {
            let backupURL = storageURL.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.moveItem(at: storageURL, to: backupURL)
            SecureFileWriter.hardenExistingFile(at: backupURL)
            return
        }
        let sorted = Self.sorted(decoded)
        lock.lock()
        storageItems = sorted
        lock.unlock()
        notifyItemsChanged()
    }

    private func persistLocked(_ snapshot: [QuickSnippet]) {
        let url = storageURL
        let shouldTightenDir = (url == Self.defaultStorageURL)
        let writeBlock: @Sendable () -> Void = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(snapshot) {
                try? SecureFileWriter.writePrivate(data, to: url, tightenDirectoryPermissions: shouldTightenDir)
            }
        }
        if persistAsynchronously {
            saveQueue.async(execute: writeBlock)
        } else {
            writeBlock()
        }
    }
}

/// Persistent store for clipboard history with sensitive-pasteboard filtering (e.g. password managers).
public final class ClipboardHistoryStore: ObservableObject, @unchecked Sendable {
    public static let shared = ClipboardHistoryStore()

    private static let defaultStorageURL: URL = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("aetherkey-xctest-clipboard-\(ProcessInfo.processInfo.processIdentifier).json")
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("AetherKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("clipboard_history.json")
    }()

    private static let sensitiveTypeIdentifiers: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "com.apple.is-remote-clipboard",
        "de.petermaurer.TransientPasteboardType",
        "com.typeit4me.clipping",
        "Pasteboard generator type",
        "com.apple.Passwords",
        "net.antelle.keeweb"
    ]

    private static let sensitiveTypePrefixes: [String] = [
        "com.agilebits.onepassword",
        "com.bitwarden.",
        "org.keepassxc.",
        "com.dashlane.",
        "com.lastpass.",
        "com.apple.Passwords"
    ]

    private let lock = NSLock()
    private let storageURL: URL
    private let maxItems: Int
    private let saveQueue = DispatchQueue(label: "com.aethernative.AetherKey.clipboard-save", qos: .utility)
    private let persistAsynchronously: Bool
    private var monitorTimer: DispatchSourceTimer?
    private var lastChangeCounts: [String: Int] = [:]
    private var storageItems: [ClipboardItem] = []

    public var items: [ClipboardItem] {
        lock.lock()
        defer { lock.unlock() }
        return storageItems
    }

    private func notifyItemsChanged() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    public init(storageURL: URL? = nil, maxItems: Int = 50) {
        self.storageURL = storageURL ?? Self.defaultStorageURL
        self.maxItems = max(1, maxItems)
        let env = ProcessInfo.processInfo.environment
        let isTest = env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        self.persistAsynchronously = (storageURL == nil && !isTest)
        loadFromDisk()
    }

    public func flushPendingWrites() {
        saveQueue.sync {}
    }

    deinit {
        stopMonitoring()
    }

    public func startMonitoring() {
        let startBlock: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let generalName = NSPasteboard.general.name.rawValue
            let changeCount = NSPasteboard.general.changeCount
            self.lock.lock()
            if self.monitorTimer != nil {
                self.lock.unlock()
                return
            }
            self.lastChangeCounts[generalName] = changeCount

            // Poll NSPasteboard.general strictly on the main queue (AppKit is not thread-safe).
            // Checking `changeCount` is a fast O(1) read; disk writes remain asynchronous on `saveQueue`.
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .milliseconds(1200), repeating: .milliseconds(1200), leeway: .milliseconds(400))
            timer.setEventHandler { [weak self] in
                self?.capturePasteboardIfNeeded(.general)
            }
            self.monitorTimer = timer
            self.lock.unlock()
            timer.resume()
        }
        if Thread.isMainThread {
            startBlock()
        } else {
            DispatchQueue.main.async(execute: startBlock)
        }
    }

    public func stopMonitoring() {
        lock.lock()
        let timer = monitorTimer
        monitorTimer = nil
        lock.unlock()
        timer?.cancel()
    }

    public func capturePasteboardIfNeeded(_ pasteboard: NSPasteboard = .general) {
        guard AetherSettings.shared.snapshot.isClipboardHistoryEnabled else { return }

        let pbName = pasteboard.name.rawValue
        let currentCount = pasteboard.changeCount
        lock.lock()
        if lastChangeCounts[pbName] == currentCount {
            lock.unlock()
            return
        }
        lastChangeCounts[pbName] = currentCount
        lock.unlock()

        guard !Self.isSensitivePasteboard(pasteboard) else { return }
        guard let text = pasteboard.string(forType: .string) else { return }
        guard !Self.isLikelySensitiveSecret(text) else { return }
        recordText(text)
    }

    public static func isSensitivePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        var allTypes = pasteboard.types ?? []
        if let pbItems = pasteboard.pasteboardItems {
            for item in pbItems {
                allTypes.append(contentsOf: item.types)
            }
        }
        for type in allTypes {
            let identifier = type.rawValue
            if sensitiveTypeIdentifiers.contains(identifier) {
                return true
            }
            if sensitiveTypePrefixes.contains(where: { identifier.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    /// Heuristic guard preventing obvious cryptographic private keys and cloud/LLM API tokens
    /// copied from terminals or web dashboards from being written to local clipboard history.
    public static func isLikelySensitiveSecret(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16 else { return false }
        if trimmed.contains("-----BEGIN ") && trimmed.contains("PRIVATE KEY-----") {
            return true
        }
        if !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) {
            let secretPrefixes = ["sk-", "ghp_", "gho_", "ghu_", "ghs_", "github_pat_", "AKIA", "AIza", "xoxb-", "xoxp-"]
            if secretPrefixes.contains(where: { trimmed.hasPrefix($0) }) && trimmed.count >= 20 {
                return true
            }
        }
        return false
    }

    public func recordText(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= 100_000 else {
            return
        }

        lock.lock()
        var next = storageItems
        var preservedPin = false
        var preservedID = UUID()
        if let existingIdx = next.firstIndex(where: { $0.text == text }) {
            preservedPin = next[existingIdx].isPinned
            preservedID = next[existingIdx].id
            next.remove(at: existingIdx)
        }
        next.insert(
            ClipboardItem(id: preservedID, text: text, copiedAt: Date(), isPinned: preservedPin),
            at: 0
        )
        next = Self.sortedAndTrimmed(next, maxItems: maxItems)
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
    }

    public func togglePin(id: UUID) {
        lock.lock()
        var next = storageItems
        var changed = false
        if let idx = next.firstIndex(where: { $0.id == id }) {
            next[idx].isPinned.toggle()
            next = Self.sortedAndTrimmed(next, maxItems: maxItems)
            storageItems = next
            persistLocked(next)
            changed = true
        }
        lock.unlock()
        if changed { notifyItemsChanged() }
    }

    public func remove(id: UUID) {
        lock.lock()
        var next = storageItems
        next.removeAll { $0.id == id }
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
    }

    public func clearUnpinned() {
        lock.lock()
        let next = storageItems.filter(\.isPinned)
        storageItems = next
        persistLocked(next)
        lock.unlock()
        notifyItemsChanged()
    }

    public func clearAll() {
        lock.lock()
        storageItems = []
        persistLocked([])
        lock.unlock()
        notifyItemsChanged()
    }

    public func search(_ query: String) -> [ClipboardItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let snapshot = storageItems
        lock.unlock()
        guard !trimmed.isEmpty else { return snapshot }
        return snapshot.filter { $0.text.localizedCaseInsensitiveContains(trimmed) }
    }

    private static func sortedAndTrimmed(_ list: [ClipboardItem], maxItems: Int) -> [ClipboardItem] {
        var sorted = list.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            if lhs.copiedAt != rhs.copiedAt { return lhs.copiedAt > rhs.copiedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        if sorted.count > maxItems {
            for idx in stride(from: sorted.count - 1, through: 0, by: -1) {
                guard sorted.count > maxItems else { break }
                if !sorted[idx].isPinned {
                    sorted.remove(at: idx)
                }
            }
            if sorted.count > maxItems {
                sorted = Array(sorted.prefix(maxItems))
            }
        }
        return sorted
    }

    private func loadFromDisk() {
        SecureFileWriter.hardenExistingFile(at: storageURL)
        guard FileManager.default.fileExists(atPath: storageURL.path),
              let data = try? Data(contentsOf: storageURL),
              !data.isEmpty else {
            return
        }
        guard let decoded = try? JSONDecoder().decode([ClipboardItem].self, from: data) else {
            let backupURL = storageURL.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.moveItem(at: storageURL, to: backupURL)
            SecureFileWriter.hardenExistingFile(at: backupURL)
            return
        }
        let sorted = Self.sortedAndTrimmed(decoded, maxItems: maxItems)
        lock.lock()
        storageItems = sorted
        lock.unlock()
        notifyItemsChanged()
    }

    private func persistLocked(_ snapshot: [ClipboardItem]) {
        let url = storageURL
        let shouldTightenDir = (url == Self.defaultStorageURL)
        let writeBlock: @Sendable () -> Void = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(snapshot) {
                try? SecureFileWriter.writePrivate(data, to: url, tightenDirectoryPermissions: shouldTightenDir)
            }
        }
        if persistAsynchronously {
            saveQueue.async(execute: writeBlock)
        } else {
            writeBlock()
        }
    }
}
