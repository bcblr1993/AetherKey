import Foundation
import SQLite3

/// Bitmask identifying built-in offline extended lexicon domains.
/// Raw bit values match the `domain` column stored in `Resources/extended_lexicon.sqlite`.
public struct DomainLexiconMask: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let chinaPlaces      = DomainLexiconMask(rawValue: 1 << 0) // 1
    public static let idioms           = DomainLexiconMask(rawValue: 1 << 1) // 2
    public static let classicalChinese = DomainLexiconMask(rawValue: 1 << 2) // 4
    public static let poetry           = DomainLexiconMask(rawValue: 1 << 3) // 8

    public static let all: DomainLexiconMask = [
        .chinaPlaces, .idioms, .classicalChinese, .poetry
    ]

    public static let literary: DomainLexiconMask = [
        .classicalChinese, .poetry
    ]
}

/// Single candidate entry retrieved from the offline SQLite extended lexicon.
public struct DomainLexiconEntry: Sendable, Equatable {
    public let word: String
    public let domain: DomainLexiconMask
    public let tier: Int
    public let weight: Int

    public init(word: String, domain: DomainLexiconMask, tier: Int, weight: Int) {
        self.word = word
        self.domain = domain
        self.tier = tier
        self.weight = weight
    }
}

/// Read-only, mmap-backed SQLite store for built-in offline domain lexicons:
/// China places, idioms, classical Chinese, and classic poetry + verse continuations.
///
/// Concurrency & IMK safety:
/// - Never accesses other singletons (such as `AetherSettings.shared`) while holding `lock`.
/// - Performs file discovery and `sqlite3_open_v2` outside `lock` to avoid cold-start stalls.
/// - Gracefully degrades to empty results if the database file is absent.
public final class DomainLexiconStore: @unchecked Sendable {
    public static let shared = DomainLexiconStore()

    private static var transientDestructor: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    #if DEBUG
    private static let sourceRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #endif

    private final class Connection {
        let db: OpaquePointer
        let stmtExact: OpaquePointer?
        let stmtAbbr: OpaquePointer?
        let stmtCont: OpaquePointer?
        let meta: [String: String]

        init(
            db: OpaquePointer,
            stmtExact: OpaquePointer?,
            stmtAbbr: OpaquePointer?,
            stmtCont: OpaquePointer?,
            meta: [String: String]
        ) {
            self.db = db
            self.stmtExact = stmtExact
            self.stmtAbbr = stmtAbbr
            self.stmtCont = stmtCont
            self.meta = meta
        }

        deinit {
            if let stmtExact { sqlite3_finalize(stmtExact) }
            if let stmtAbbr { sqlite3_finalize(stmtAbbr) }
            if let stmtCont { sqlite3_finalize(stmtCont) }
            sqlite3_close(db)
        }
    }

    private let lock = NSLock()
    private let customDatabaseURL: URL?
    private var connection: Connection?
    private var didAttemptOpen = false

    public init(databaseURL: URL? = nil) {
        self.customDatabaseURL = databaseURL
    }

    /// Pre-opens the read-only SQLite database and warms its mmap header on a background thread.
    public func preload() {
        _ = ensureConnection()
    }

    /// Returns whether the offline SQLite database was successfully opened.
    public var isAvailable: Bool {
        ensureConnection() != nil
    }

    /// Returns metadata stored in the `meta` table (e.g. entry counts per domain).
    public func metadata() -> [String: String] {
        ensureConnection()?.meta ?? [:]
    }

    /// Returns the recorded count for a domain from `meta`, or `0` if unavailable.
    public func entryCount(for domain: DomainLexiconMask) -> Int {
        let meta = metadata()
        let key: String
        switch domain {
        case .chinaPlaces: key = "count_china_places"
        case .idioms: key = "count_idioms"
        case .classicalChinese: key = "count_classical"
        case .poetry: key = "count_poetry"
        default: key = "count_total"
        }
        return Int(meta[key] ?? "") ?? 0
    }

    /// Queries exact normalized pinyin matches across enabled domains.
    public func exactMatches(
        forPinyin rawPinyin: String,
        domains: DomainLexiconMask,
        literaryPriority: Bool = false,
        limit: Int = 16
    ) -> [DomainLexiconEntry] {
        guard !domains.isEmpty, limit > 0 else { return [] }
        let key = rawPinyin.lowercased().replacingOccurrences(of: "'", with: "")
        guard !key.isEmpty, key.count <= 96 else { return [] }
        guard let conn = ensureConnection(), let stmt = conn.stmtExact else { return [] }

        let fetchLimit = literaryPriority ? max(limit * 3, 24) : max(limit * 2, 16)
        var rows: [DomainLexiconEntry] = []
        rows.reserveCapacity(min(fetchLimit, 32))

        lock.lock()
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = key.withCString { cKey in
            sqlite3_bind_text(stmt, 1, cKey, -1, Self.transientDestructor)
        }
        sqlite3_bind_int(stmt, 2, Int32(domains.rawValue))
        sqlite3_bind_int(stmt, 3, Int32(fetchLimit))

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let textPtr = sqlite3_column_text(stmt, 0) else { continue }
            let word = String(cString: textPtr)
            let domain = DomainLexiconMask(rawValue: Int(sqlite3_column_int(stmt, 1)))
            let tier = Int(sqlite3_column_int(stmt, 2))
            let weight = Int(sqlite3_column_int(stmt, 3))
            rows.append(DomainLexiconEntry(word: word, domain: domain, tier: tier, weight: weight))
        }
        sqlite3_reset(stmt)
        lock.unlock()

        if rows.isEmpty { return [] }

        if literaryPriority {
            rows.sort { lhs, rhs in
                let lhsLit = !lhs.domain.intersection(.literary).isEmpty
                let rhsLit = !rhs.domain.intersection(.literary).isEmpty
                if lhsLit != rhsLit { return lhsLit }
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.word < rhs.word
            }
        }

        // Deduplicate words that may belong to multiple domains (e.g. a classical phrase that is also an idiom).
        var deduped: [DomainLexiconEntry] = []
        deduped.reserveCapacity(min(rows.count, limit))
        var seen = Set<String>()
        for entry in rows where seen.insert(entry.word).inserted {
            deduped.append(entry)
            if deduped.count >= limit { break }
        }
        return deduped
    }

    /// Queries initial-letter abbreviation matches (e.g. 4-char idioms like "yffs" or poetry verses like "cqmyg").
    public func abbreviationMatches(
        forAbbr rawAbbr: String,
        domains: DomainLexiconMask,
        literaryPriority: Bool = false,
        limit: Int = 8
    ) -> [DomainLexiconEntry] {
        guard !domains.isEmpty, limit > 0 else { return [] }
        let abbr = rawAbbr.lowercased().replacingOccurrences(of: "'", with: "")
        guard abbr.count >= 4, abbr.count <= 14 else { return [] }
        guard let conn = ensureConnection(), let stmt = conn.stmtAbbr else { return [] }

        let fetchLimit = max(limit * 3, 18)
        var rows: [DomainLexiconEntry] = []
        rows.reserveCapacity(min(fetchLimit, 24))

        lock.lock()
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = abbr.withCString { cAbbr in
            sqlite3_bind_text(stmt, 1, cAbbr, -1, Self.transientDestructor)
        }
        sqlite3_bind_int(stmt, 2, Int32(domains.rawValue))
        sqlite3_bind_int(stmt, 3, Int32(fetchLimit))

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let textPtr = sqlite3_column_text(stmt, 0) else { continue }
            let word = String(cString: textPtr)
            let domain = DomainLexiconMask(rawValue: Int(sqlite3_column_int(stmt, 1)))
            let tier = Int(sqlite3_column_int(stmt, 2))
            let weight = Int(sqlite3_column_int(stmt, 3))
            rows.append(DomainLexiconEntry(word: word, domain: domain, tier: tier, weight: weight))
        }
        sqlite3_reset(stmt)
        lock.unlock()

        if rows.isEmpty { return [] }

        if literaryPriority {
            rows.sort { lhs, rhs in
                let lhsLit = !lhs.domain.intersection(.literary).isEmpty
                let rhsLit = !rhs.domain.intersection(.literary).isEmpty
                if lhsLit != rhsLit { return lhsLit }
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.word < rhs.word
            }
        }

        var deduped: [DomainLexiconEntry] = []
        deduped.reserveCapacity(min(rows.count, limit))
        var seen = Set<String>()
        for entry in rows where seen.insert(entry.word).inserted {
            deduped.append(entry)
            if deduped.count >= limit { break }
        }
        return deduped
    }

    /// Queries poetry / classical next-line continuations given the committed preceding text and current pinyin input.
    public func continuationMatches(
        precedingText: String,
        input rawInput: String,
        domains: DomainLexiconMask,
        limit: Int = 5
    ) -> [String] {
        let contDomains = domains.intersection(.literary)
        guard !contDomains.isEmpty, limit > 0 else { return [] }
        let code = rawInput.lowercased().replacingOccurrences(of: "'", with: "")
        guard !code.isEmpty, code.allSatisfy({ $0.isASCII && $0.isLetter }) else { return [] }

        let trimmedPrev = Self.trailingChineseClause(from: precedingText)
        guard trimmedPrev.count >= 3 else { return [] }
        guard let conn = ensureConnection(), let stmt = conn.stmtCont else { return [] }

        // Check full trailing clause plus suffix lengths 7, 5, 4 (covering 7-char / 5-char / 4-char lines)
        var clauses: [String] = [trimmedPrev]
        for len in [7, 6, 5, 4] where trimmedPrev.count > len {
            let sub = String(trimmedPrev.suffix(len))
            if !clauses.contains(sub) { clauses.append(sub) }
        }

        var results: [String] = []
        var seen = Set<String>()

        lock.lock()
        for clause in clauses {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            _ = clause.withCString { cClause in
                sqlite3_bind_text(stmt, 1, cClause, -1, Self.transientDestructor)
            }
            sqlite3_bind_int(stmt, 2, Int32(contDomains.rawValue))
            sqlite3_bind_int(stmt, 3, 24)

            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let nextPtr = sqlite3_column_text(stmt, 0),
                      let pyPtr = sqlite3_column_text(stmt, 1),
                      let abbrPtr = sqlite3_column_text(stmt, 2) else { continue }
                let nextText = String(cString: nextPtr)
                let nextPinyin = String(cString: pyPtr)
                let nextAbbr = String(cString: abbrPtr)
                if nextPinyin.hasPrefix(code) || nextAbbr.hasPrefix(code) {
                    if seen.insert(nextText).inserted {
                        results.append(nextText)
                        if results.count >= limit { break }
                    }
                }
            }
            sqlite3_reset(stmt)
            if results.count >= limit { break }
        }
        lock.unlock()

        return results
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
            _ = opened // deinit closes duplicate outside lock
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
            candidates.append(Bundle.main.url(forResource: "extended_lexicon", withExtension: "sqlite"))
            candidates.append(Bundle(for: DomainLexiconStore.self).url(forResource: "extended_lexicon", withExtension: "sqlite"))
            #if DEBUG
            candidates.append(sourceRoot.appendingPathComponent("Resources/extended_lexicon.sqlite"))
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

        // Configure read-only mmap window (32 MB) for sub-millisecond cold/warm lookups.
        sqlite3_exec(openedDB, "PRAGMA query_only = ON;", nil, nil, nil)
        sqlite3_exec(openedDB, "PRAGMA mmap_size = 33554432;", nil, nil, nil)
        sqlite3_exec(openedDB, "PRAGMA temp_store = MEMORY;", nil, nil, nil)

        var stmtExact: OpaquePointer?
        let exactSQL = "SELECT word, domain, tier, weight FROM entries WHERE pinyin = ?1 AND (domain & ?2) != 0 ORDER BY tier ASC, weight DESC LIMIT ?3;"
        sqlite3_prepare_v2(openedDB, exactSQL, -1, &stmtExact, nil)

        var stmtAbbr: OpaquePointer?
        let abbrSQL = "SELECT word, domain, tier, weight FROM entries WHERE abbr = ?1 AND (domain & ?2) != 0 ORDER BY tier ASC, weight DESC LIMIT ?3;"
        sqlite3_prepare_v2(openedDB, abbrSQL, -1, &stmtAbbr, nil)

        var stmtCont: OpaquePointer?
        let contSQL = "SELECT next_text, next_pinyin, next_abbr FROM continuations WHERE prev_text = ?1 AND (domain & ?2) != 0 ORDER BY weight DESC LIMIT ?3;"
        sqlite3_prepare_v2(openedDB, contSQL, -1, &stmtCont, nil)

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
            stmtExact: stmtExact,
            stmtAbbr: stmtAbbr,
            stmtCont: stmtCont,
            meta: meta
        )
    }

    private static func trailingChineseClause(from text: String) -> String {
        guard !text.isEmpty else { return "" }
        // Ignore trailing punctuation/whitespace so "床前明月光，" still matches "床前明月光"
        let ignorable = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "，。！？、；：,.!?;:\"'“”‘’《》【】（）()"))
        var scalars = Array(text.unicodeScalars)
        while let last = scalars.last, ignorable.contains(last) {
            scalars.removeLast()
        }
        var collected: [UnicodeScalar] = []
        for scalar in scalars.reversed() {
            let v = scalar.value
            let isCJK = (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0x20000...0x323AF).contains(v)
            if isCJK {
                collected.append(scalar)
                if collected.count >= 12 { break }
            } else {
                break
            }
        }
        return String(String.UnicodeScalarView(collected.reversed()))
    }
}
