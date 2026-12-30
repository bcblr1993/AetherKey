import Foundation
import SQLite3

/// Read-only, mmap-backed SQLite store for AetherKey's core Pinyin lexicon,
/// precomputed weighted Jianpin (initial-letter abbreviation) index, and
/// statistical unigram/bigram language model (`Resources/core_lexicon.sqlite`).
///
/// Concurrency & IMK safety:
/// - Never accesses other singletons while holding `lock`.
/// - Performs file discovery and `sqlite3_open_v2` strictly outside `lock`.
/// - Uses bounded hot caches (< 1 MB) for nanosecond inner-loop DP lookups.
/// - Gracefully reports `isAvailable == false` if the SQLite file is absent.
public final class CoreLexiconStore: @unchecked Sendable {
    public static let shared = CoreLexiconStore()

    public struct WeightedAbbreviationEntry: Sendable, Equatable {
        public let word: String
        public let syllables: [String]

        public init(word: String, syllables: [String]) {
            self.word = word
            self.syllables = syllables
        }
    }

    private static var transientDestructor: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    #if DEBUG
    private static let sourceRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #endif

    private final class Connection {
        let db: OpaquePointer
        let stmtPhrase: OpaquePointer?
        let stmtAbbr: OpaquePointer?
        let stmtUnigram: OpaquePointer?
        let stmtBigram: OpaquePointer?
        let meta: [String: String]

        init(
            db: OpaquePointer,
            stmtPhrase: OpaquePointer?,
            stmtAbbr: OpaquePointer?,
            stmtUnigram: OpaquePointer?,
            stmtBigram: OpaquePointer?,
            meta: [String: String]
        ) {
            self.db = db
            self.stmtPhrase = stmtPhrase
            self.stmtAbbr = stmtAbbr
            self.stmtUnigram = stmtUnigram
            self.stmtBigram = stmtBigram
            self.meta = meta
        }

        deinit {
            if let stmtPhrase { sqlite3_finalize(stmtPhrase) }
            if let stmtAbbr { sqlite3_finalize(stmtAbbr) }
            if let stmtUnigram { sqlite3_finalize(stmtUnigram) }
            if let stmtBigram { sqlite3_finalize(stmtBigram) }
            sqlite3_close(db)
        }
    }

    private static let maxPhraseCacheEntries = 2_048
    private static let maxAbbrCacheEntries = 512
    private static let maxUnigramCacheEntries = 8_192
    private static let maxBigramCacheEntries = 8_192

    private let lock = NSLock()
    private let customDatabaseURL: URL?
    private var connection: Connection?
    private var didAttemptOpen = false

    private var phraseCache: [String: [String]] = [:]
    private var abbrCache: [String: [WeightedAbbreviationEntry]] = [:]
    private var unigramCache: [String: Int] = [:]
    private var unigramMissCache: Set<String> = []
    private var bigramCache: [String: Int] = [:]
    private var bigramMissCache: Set<String> = []

    public init(databaseURL: URL? = nil) {
        self.customDatabaseURL = databaseURL
    }

    /// Pre-opens the read-only SQLite database and warms its mmap header.
    public func preload() {
        _ = ensureConnection()
    }

    /// Returns whether `core_lexicon.sqlite` was successfully opened.
    public var isAvailable: Bool {
        ensureConnection() != nil
    }

    /// Returns metadata stored in the `meta` table.
    public func metadata() -> [String: String] {
        ensureConnection()?.meta ?? [:]
    }

    /// Returns total core lexicon phrase count recorded in `meta`.
    public var entryCount: Int {
        Int(metadata()["entry_count"] ?? "") ?? 0
    }

    /// Looks up ranked phrases for a pinyin key (e.g. "nihao" -> ["你好", ...]).
    public func phrases(for key: String) -> [String]? {
        guard !key.isEmpty, key.count <= 96 else { return nil }
        guard let conn = ensureConnection(), let stmt = conn.stmtPhrase else { return nil }

        lock.lock()
        if let cached = phraseCache[key] {
            lock.unlock()
            return cached.isEmpty ? nil : cached
        }

        var result: [String] = []
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = key.withCString { cKey in
            sqlite3_bind_text(stmt, 1, cKey, -1, Self.transientDestructor)
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            let joined = String(cString: ptr)
            if !joined.isEmpty {
                result = joined.split(separator: "\t", omittingEmptySubsequences: true).map(String.init)
            }
        }
        sqlite3_reset(stmt)

        if phraseCache.count >= Self.maxPhraseCacheEntries {
            Self.pruneHalf(&phraseCache)
        }
        phraseCache[key] = result
        lock.unlock()

        return result.isEmpty ? nil : result
    }

    /// Looks up precomputed weighted abbreviation entries for an initial-letter acronym (e.g. "jsj").
    public func abbreviationEntries(for acronym: String) -> [WeightedAbbreviationEntry]? {
        guard acronym.count >= 2, acronym.count <= 5 else { return nil }
        guard let conn = ensureConnection(), let stmt = conn.stmtAbbr else { return nil }

        lock.lock()
        if let cached = abbrCache[acronym] {
            lock.unlock()
            return cached.isEmpty ? nil : cached
        }

        var entries: [WeightedAbbreviationEntry] = []
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = acronym.withCString { cKey in
            sqlite3_bind_text(stmt, 1, cKey, -1, Self.transientDestructor)
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            let raw = String(cString: ptr)
            for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let word = String(parts[0])
                let syllables = parts[1].split(separator: ",", omittingEmptySubsequences: true).map(String.init)
                if !word.isEmpty, !syllables.isEmpty {
                    entries.append(WeightedAbbreviationEntry(word: word, syllables: syllables))
                }
            }
        }
        sqlite3_reset(stmt)

        if abbrCache.count >= Self.maxAbbrCacheEntries {
            Self.pruneHalf(&abbrCache)
        }
        abbrCache[acronym] = entries
        lock.unlock()

        return entries.isEmpty ? nil : entries
    }

    /// Looks up scaled log10 unigram score for `word` from `unigrams` table.
    public func unigramScore(for word: String) -> Int? {
        guard !word.isEmpty, word.count <= 32 else { return nil }
        guard let conn = ensureConnection(), let stmt = conn.stmtUnigram else { return nil }

        lock.lock()
        if let cached = unigramCache[word] {
            lock.unlock()
            return cached
        }
        if unigramMissCache.contains(word) {
            lock.unlock()
            return nil
        }

        var found: Int?
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = word.withCString { cWord in
            sqlite3_bind_text(stmt, 1, cWord, -1, Self.transientDestructor)
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            found = Int(sqlite3_column_int(stmt, 0))
        }
        sqlite3_reset(stmt)

        if let found {
            if unigramCache.count >= Self.maxUnigramCacheEntries {
                Self.pruneHalf(&unigramCache)
            }
            unigramCache[word] = found
        } else {
            if unigramMissCache.count >= Self.maxUnigramCacheEntries {
                Self.pruneHalf(&unigramMissCache)
            }
            unigramMissCache.insert(word)
        }
        lock.unlock()
        return found
    }

    /// Looks up bigram transition bonus for `(prev, next)` from `bigrams` table.
    public func bigramBonus(prev: String, next: String) -> Int? {
        guard !prev.isEmpty, !next.isEmpty else { return nil }
        guard let conn = ensureConnection(), let stmt = conn.stmtBigram else { return nil }

        let key = "\(prev)\t\(next)"
        lock.lock()
        if let cached = bigramCache[key] {
            lock.unlock()
            return cached
        }
        if bigramMissCache.contains(key) {
            lock.unlock()
            return nil
        }

        var found: Int?
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = key.withCString { cKey in
            sqlite3_bind_text(stmt, 1, cKey, -1, Self.transientDestructor)
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            found = Int(sqlite3_column_int(stmt, 0))
        }
        sqlite3_reset(stmt)

        if let found {
            if bigramCache.count >= Self.maxBigramCacheEntries {
                Self.pruneHalf(&bigramCache)
            }
            bigramCache[key] = found
        } else {
            if bigramMissCache.count >= Self.maxBigramCacheEntries {
                Self.pruneHalf(&bigramMissCache)
            }
            bigramMissCache.insert(key)
        }
        lock.unlock()
        return found
    }

    private static func pruneHalf<K: Hashable, V>(_ cache: inout [K: V]) {
        let dropCount = cache.count / 2
        guard dropCount > 0 else { return }
        for key in cache.keys.prefix(dropCount) {
            cache.removeValue(forKey: key)
        }
    }

    private static func pruneHalf<T: Hashable>(_ set: inout Set<T>) {
        let dropCount = set.count / 2
        guard dropCount > 0 else { return }
        for elem in set.prefix(dropCount) {
            set.remove(elem)
        }
    }

    // MARK: - Connection Lifecycle

    private func ensureConnection() -> Connection? {
        lock.lock()
        if didAttemptOpen {
            let existing = connection
            lock.unlock()
            return existing
        }
        lock.unlock()

        let opened = Self.openConnection(customURL: customDatabaseURL)

        lock.lock()
        if didAttemptOpen {
            let existing = connection
            lock.unlock()
            _ = opened
            return existing
        }
        connection = opened
        didAttemptOpen = true
        lock.unlock()
        return opened
    }

    private static func openConnection(customURL: URL?) -> Connection? {
        var candidates: [URL?] = []
        if let customURL {
            candidates.append(customURL)
        } else {
            candidates.append(Bundle.main.url(forResource: "core_lexicon", withExtension: "sqlite"))
            candidates.append(Bundle(for: CoreLexiconStore.self).url(forResource: "core_lexicon", withExtension: "sqlite"))
            #if DEBUG
            candidates.append(sourceRoot.appendingPathComponent("Resources/core_lexicon.sqlite"))
            #endif
        }

        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return nil
        }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let openedDB = db else {
            if let db { sqlite3_close(db) }
            return nil
        }

        sqlite3_exec(openedDB, "PRAGMA query_only = ON;", nil, nil, nil)
        sqlite3_exec(openedDB, "PRAGMA mmap_size = 33554432;", nil, nil, nil)
        sqlite3_exec(openedDB, "PRAGMA temp_store = MEMORY;", nil, nil, nil)

        var stmtPhrase: OpaquePointer?
        sqlite3_prepare_v2(openedDB, "SELECT words FROM phrases WHERE pinyin = ?1;", -1, &stmtPhrase, nil)

        var stmtAbbr: OpaquePointer?
        sqlite3_prepare_v2(openedDB, "SELECT entries FROM abbreviations WHERE acronym = ?1;", -1, &stmtAbbr, nil)

        var stmtUnigram: OpaquePointer?
        sqlite3_prepare_v2(openedDB, "SELECT score FROM unigrams WHERE word = ?1;", -1, &stmtUnigram, nil)

        var stmtBigram: OpaquePointer?
        sqlite3_prepare_v2(openedDB, "SELECT bonus FROM bigrams WHERE pair = ?1;", -1, &stmtBigram, nil)

        var meta: [String: String] = [:]
        var stmtMeta: OpaquePointer?
        if sqlite3_prepare_v2(openedDB, "SELECT key, value FROM meta;", -1, &stmtMeta, nil) == SQLITE_OK,
           let stmtMeta {
            while sqlite3_step(stmtMeta) == SQLITE_ROW {
                if let kPtr = sqlite3_column_text(stmtMeta, 0),
                   let vPtr = sqlite3_column_text(stmtMeta, 1) {
                    meta[String(cString: kPtr)] = String(cString: vPtr)
                }
            }
            sqlite3_finalize(stmtMeta)
        }

        return Connection(
            db: openedDB,
            stmtPhrase: stmtPhrase,
            stmtAbbr: stmtAbbr,
            stmtUnigram: stmtUnigram,
            stmtBigram: stmtBigram,
            meta: meta
        )
    }
}
