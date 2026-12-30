import Combine
import Foundation

/// Synchronizes `UserLexicon` and `QuickSnippetStore` with a user-selected directory or iCloud Drive folder.
public final class LexiconSyncManager: ObservableObject, @unchecked Sendable {
    public static let shared = LexiconSyncManager()

    public struct SyncResult: Sendable, Equatable {
        public let syncedFolderURL: URL
        public let mergedCustomPhrases: Int
        public let mergedLearnedWords: Int
        public let mergedSnippets: Int
        public let timestamp: Date

        public init(
            syncedFolderURL: URL,
            mergedCustomPhrases: Int,
            mergedLearnedWords: Int,
            mergedSnippets: Int,
            timestamp: Date = Date()
        ) {
            self.syncedFolderURL = syncedFolderURL
            self.mergedCustomPhrases = mergedCustomPhrases
            self.mergedLearnedWords = mergedLearnedWords
            self.mergedSnippets = mergedSnippets
            self.timestamp = timestamp
        }
    }

    public enum SyncError: LocalizedError, Sendable, Equatable {
        case missingSyncFolder
        case invalidRemoteSnippetsFormat

        public var errorDescription: String? {
            switch self {
            case .missingSyncFolder:
                return "未配置同步目录且未检测到 iCloud Drive，请先在设置中选择同步文件夹。"
            case .invalidRemoteSnippetsFormat:
                return "同步目录中的 snippets.json 格式无效，无法合并常用语。"
            }
        }
    }

    private let lock = NSLock()
    private let syncExecutionLock = NSLock()
    private var _lastSyncAt: Date?
    private var _lastSyncMessage: String = ""

    public var lastSyncAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSyncAt
    }

    public var lastSyncMessage: String {
        lock.lock()
        defer { lock.unlock() }
        return _lastSyncMessage
    }

    public init() {}

    /// Returns `<iCloudDrive>/AetherKey` when the system iCloud Drive root exists on disk.
    public func defaultICloudDirectoryURL() -> URL? {
        let cloudDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cloudDocs.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        return cloudDocs.appendingPathComponent("AetherKey", isDirectory: true)
    }

    private func publishSyncStatus(at date: Date?, message: String) {
        lock.lock()
        if let date { _lastSyncAt = date }
        _lastSyncMessage = message
        lock.unlock()
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    /// Performs a coordinated, mutually-exclusive two-way merge between local stores
    /// and `user_lexicon.json` / `snippets.json` (+ optional `snippets_tombstones.json`) in the target folder.
    @discardableResult
    public func syncNow(
        lexicon: UserLexicon = .shared,
        snippets: QuickSnippetStore = .shared,
        folderURL: URL? = nil
    ) throws -> SyncResult {
        syncExecutionLock.lock()
        defer { syncExecutionLock.unlock() }

        do {
            let targetFolder = try resolveSyncFolderURL(explicit: folderURL)
            try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)

            let remoteLexiconURL = targetFolder.appendingPathComponent("user_lexicon.json")
            let remoteSnippetsURL = targetFolder.appendingPathComponent("snippets.json")
            let remoteTombstonesURL = targetFolder.appendingPathComponent("snippets_tombstones.json")

            var mergedCustomPhrases = 0
            var mergedLearnedWords = 0
            var mergedSnippets = 0

            if let remoteData = try coordinatedReadIfPresent(at: remoteLexiconURL), !remoteData.isEmpty {
                let summary = try lexicon.importData(remoteData, mode: .merge)
                mergedCustomPhrases = summary.customPhraseCount
                mergedLearnedWords = summary.learnedWordCount
            }

            let incomingTombstones: [UUID: Date]
            if let tombstoneData = try coordinatedReadIfPresent(at: remoteTombstonesURL),
               !tombstoneData.isEmpty,
               let decodedTombstones = try? JSONDecoder().decode([UUID: Date].self, from: tombstoneData) {
                incomingTombstones = decodedTombstones
            } else {
                incomingTombstones = [:]
            }

            if let remoteSnippetsData = try coordinatedReadIfPresent(at: remoteSnippetsURL), !remoteSnippetsData.isEmpty {
                guard let remoteSnippets = try? JSONDecoder().decode([QuickSnippet].self, from: remoteSnippetsData) else {
                    throw SyncError.invalidRemoteSnippetsFormat
                }
                mergedSnippets = snippets.mergeSnippets(remoteSnippets, incomingTombstones: incomingTombstones)
            } else if !incomingTombstones.isEmpty {
                mergedSnippets = snippets.mergeSnippets([], incomingTombstones: incomingTombstones)
            }

            let mergedLexiconData = try lexicon.exportJSONData()
            try coordinatedWrite(mergedLexiconData, to: remoteLexiconURL)

            let mergedSnippetsData = try snippets.exportSnippetsData()
            try coordinatedWrite(mergedSnippetsData, to: remoteSnippetsURL)

            if !snippets.deletedTombstones.isEmpty {
                let tombstonesData = try snippets.exportTombstonesData()
                try coordinatedWrite(tombstonesData, to: remoteTombstonesURL)
            }

            let now = Date()
            let result = SyncResult(
                syncedFolderURL: targetFolder,
                mergedCustomPhrases: mergedCustomPhrases,
                mergedLearnedWords: mergedLearnedWords,
                mergedSnippets: mergedSnippets,
                timestamp: now
            )

            let summaryMessage = "同步完成：合并短语 \(mergedCustomPhrases) 条，学习词 \(mergedLearnedWords) 条，常用语 \(mergedSnippets) 条。"
            publishSyncStatus(at: now, message: summaryMessage)

            return result
        } catch {
            publishSyncStatus(at: nil, message: error.localizedDescription)
            throw error
        }
    }

    private func coordinatedReadIfPresent(at url: URL) throws -> Data? {
        let fm = FileManager.default
        if fm.isUbiquitousItem(at: url) {
            try? fm.startDownloadingUbiquitousItem(at: url)
        }
        guard fm.fileExists(atPath: url.path) else { return nil }

        var coordinatorError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            readResult = Result { try Data(contentsOf: coordinatedURL) }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        return try readResult?.get()
    }

    private func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinatorError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { coordinatedURL in
            do {
                try SecureFileWriter.writePrivate(data, to: coordinatedURL)
            } catch {
                writeError = error
            }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        if let writeError {
            throw writeError
        }
    }

    private func resolveSyncFolderURL(explicit folderURL: URL?) throws -> URL {
        if let folderURL {
            return folderURL
        }
        let configured = AetherSettings.shared.snapshot.syncFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            let expanded = (configured as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        if let icloudURL = defaultICloudDirectoryURL() {
            return icloudURL
        }
        throw SyncError.missingSyncFolder
    }
}
