import Foundation

/// Represents a segmented syllable or partial syllable token with its raw buffer offset.
public struct SyllableToken: Sendable, Equatable {
    public let text: String
    public let rawEndOffset: Int
    public let isComplete: Bool
}

/// Bounded, on-device dictionary continuation lookup. No surrounding text is persisted.
enum PinyinContext {
    static func suffix(_ text: String) -> String {
        String(text.reversed().prefix(while: { char in
            char.unicodeScalars.allSatisfy { scalar in
                (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
                    || (0x20000...0x323AF).contains(scalar.value)
            }
        }).prefix(4).reversed())
    }

    private static let readings: [Character: [String]] = {
        var rows: [Character: [(String, Int)]] = [:]
        for (reading, characters) in PinyinLexicon.syllablesChars {
            for (rank, text) in characters.enumerated() where text.count == 1 {
                rows[text.first!, default: []].append((reading, rank))
            }
        }
        return rows.mapValues { values in
            values.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }.map(\.0)
        }
    }()

    static func characterReadings(_ char: Character) -> [String] { readings[char] ?? [] }

    static func preload() { _ = readings.count }

    static func continuations(
        input: String,
        precedingText: String,
        domainLexicon: DomainLexiconStore = .shared,
        enabledDomains: DomainLexiconMask = AetherSettings.shared.enabledDomainLexicons
    ) -> [String] {
        var result: [String] = []; var seen = Set<String>()
        if !enabledDomains.intersection(.literary).isEmpty {
            for nextVerse in domainLexicon.continuationMatches(
                precedingText: precedingText,
                input: input,
                domains: enabledDomains,
                limit: 4
            ) where seen.insert(nextVerse).inserted {
                result.append(nextVerse)
            }
        }
        let context = suffix(precedingText)
        guard !context.isEmpty, input.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") }) else { return result }
        let code = input.replacingOccurrences(of: "'", with: "")
        for count in stride(from: context.count, through: 1, by: -1) {
            let prefix = String(context.suffix(count))
            var variants = [""]
            for char in prefix {
                guard let choices = readings[char] else { variants = []; break }
                variants = Array(variants.flatMap { base in choices.map { base + $0 } }.prefix(32))
            }
            for reading in variants {
                for phrase in PinyinLexicon.phrases(for: reading + code) ?? [] where phrase.hasPrefix(prefix) {
                    let rest = String(phrase.dropFirst(count))
                    if !rest.isEmpty, seen.insert(rest).inserted { result.append(rest) }
                }
            }
        }
        return result
    }
}

/// Pinyin segmentation, sentence composition, contextual ranking and partial selection.
public final class PinyinEngine: Sendable {
    public static let shared = PinyinEngine()
    
    /// All valid syllable prefixes (length 1..5) for fast incremental typing detection
    private let validPrefixes: Set<String>
    
    private let userLexicon: UserLexicon
    private let domainLexicon: DomainLexiconStore

    public init(userLexicon: UserLexicon = .shared, domainLexicon: DomainLexiconStore = .shared) {
        self.userLexicon = userLexicon
        self.domainLexicon = domainLexicon
        var prefixes = Set<String>()
        for s in PinyinLexicon.allSyllables {
            let chars = Array(s)
            for len in 1..<chars.count {
                prefixes.insert(String(chars[0..<len]))
            }
        }
        for initKey in PinyinLexicon.initialExpansions.keys {
            prefixes.insert(initKey)
        }
        self.validPrefixes = prefixes
    }
    
    /// Pre-warms mmap stores and lightweight indexes in background so the first keystroke has zero I/O latency.
    public func preload() {
        CoreLexiconStore.shared.preload()
        _ = PinyinLexicon.syllablesChars.count
        _ = userLexicon.learnedEntryCount
        PinyinContext.preload()
        domainLexicon.preload()
        LanguageModel.shared.preload()
        EnglishMixEngine.shared.preload()
        UModeChaiziEngine.shared.preload()
    }
    
    /// Dynamic programming based maximal syllable segmenter (compatibility API).
    public func segment(rawInput: String) -> [String] {
        let tokens = segmentTokens(rawInput: rawInput)
        return tokens.map(\.text)
    }
    
    /// Formats raw pinyin input with syllable separator apostrophes (e.g. "nihao" -> "ni'hao").
    public func formatSegmentedPinyin(rawInput: String) -> String {
        let tokens = segmentTokens(rawInput: rawInput)
        guard !tokens.isEmpty else { return rawInput }
        return tokens.map(\.text).joined(separator: "'")
    }
    
    /// Tokenizes raw input into complete syllables and/or trailing/initial prefixes, preserving raw offsets.
    public func segmentTokens(rawInput: String) -> [SyllableToken] {
        let lower = rawInput.lowercased().replacingOccurrences(of: "ü", with: "v")
        let rawChars = Array(lower)
        let totalLen = rawChars.count
        guard totalLen > 0 else { return [] }
        
        // Split into apostrophe-delimited segments while tracking exact offsets in rawInput
        var chunks: [(text: String, rawStart: Int, rawEndAfterApostrophe: Int)] = []
        var chunkStart = 0
        var i = 0
        while i < totalLen {
            if rawChars[i] == "'" {
                if i > chunkStart {
                    let sub = String(rawChars[chunkStart..<i])
                    var endIdx = i
                    while endIdx < totalLen && rawChars[endIdx] == "'" {
                        endIdx += 1
                    }
                    chunks.append((sub, chunkStart, endIdx))
                    chunkStart = endIdx
                    i = endIdx
                    continue
                } else {
                    chunkStart = i + 1
                }
            }
            i += 1
        }
        if chunkStart < totalLen {
            let sub = String(rawChars[chunkStart..<totalLen])
            chunks.append((sub, chunkStart, totalLen))
        }
        
        var allTokens: [SyllableToken] = []
        for chunk in chunks {
            let subTokens = segmentChunk(
                text: chunk.text,
                rawStart: chunk.rawStart,
                chunkFinalEnd: chunk.rawEndAfterApostrophe
            )
            allTokens.append(contentsOf: subTokens)
        }
        return allTokens
    }
    
    private func segmentChunk(text: String, rawStart: Int, chunkFinalEnd: Int) -> [SyllableToken] {
        var normalized = text
        if normalized.contains("gn") && !PinyinLexicon.allSyllables.contains(normalized) {
            for (typo, fix) in [("agn", "ang"), ("egn", "eng"), ("ign", "ing"), ("ogn", "ong")] where normalized.contains(typo) {
                normalized = normalized.replacingOccurrences(of: typo, with: fix)
            }
        }
        
        let chars = Array(normalized)
        let n = chars.count
        guard n > 0 else { return [] }
        
        struct DPState {
            let tokens: [SyllableToken]
            let cost: Int
        }
        
        var dp: [DPState?] = Array(repeating: nil, count: n + 1)
        dp[0] = DPState(tokens: [], cost: 0)
        
        for idx in 0..<n {
            guard let cur = dp[idx] else { continue }
            let maxLen = min(6, n - idx)
            for len in 1...maxLen {
                let sub = String(chars[idx..<(idx + len)])
                let isEndOfChunk = (idx + len == n)
                let rawEnd = isEndOfChunk ? chunkFinalEnd : (rawStart + idx + len)
                
                if PinyinLexicon.allSyllables.contains(sub) {
                    // Valid full syllable: low cost (10 per syllable; rare standalone syllables penalized in multi-syllable strings)
                    let isRareSyllable = n > len && Self.rareStandaloneSyllables.contains(sub)
                    let stepCost = isRareSyllable ? 24 : 10
                    let newCost = cur.cost + stepCost
                    if dp[idx + len] == nil || newCost < dp[idx + len]!.cost {
                        let tok = SyllableToken(text: sub, rawEndOffset: rawEnd, isComplete: true)
                        dp[idx + len] = DPState(tokens: cur.tokens + [tok], cost: newCost)
                    }
                } else if sub == "r", idx > 0,
                          let prevTok = cur.tokens.last, prevTok.isComplete,
                          prevTok.text != "r", prevTok.text != "er", prevTok.text != "e" {
                    // Erhua suffix 'r' attached after a complete syllable (e.g. yihuir, zher, yidianr)
                    let newCost = cur.cost + 14
                    if dp[idx + len] == nil || newCost < dp[idx + len]!.cost {
                        let tok = SyllableToken(text: "r", rawEndOffset: rawEnd, isComplete: true)
                        dp[idx + len] = DPState(tokens: cur.tokens + [tok], cost: newCost)
                    }
                } else if validPrefixes.contains(sub) && len <= 5 {
                    // Partial prefix or initial consonant (e.g. "zh", "ch", "sh", "n", "h", "zho", "zhon")
                    // Higher cost so full syllables are always preferred when valid
                    let stepCost = (sub == "zh" || sub == "ch" || sub == "sh") ? 26 : (len == 1 ? 28 : 30)
                    let newCost = cur.cost + stepCost
                    if dp[idx + len] == nil || newCost < dp[idx + len]!.cost {
                        let tok = SyllableToken(text: sub, rawEndOffset: rawEnd, isComplete: false)
                        dp[idx + len] = DPState(tokens: cur.tokens + [tok], cost: newCost)
                    }
                }
            }
        }
        
        return dp[n]?.tokens ?? []
    }
    
    /// Pre-sorted list of all valid syllables so hot-path `expandPrefix` avoids sorting on every call.
    private static let sortedAllSyllables: [String] = PinyinLexicon.allSyllables.sorted()

    /// Expands an incomplete syllable prefix or initial consonant to top full syllables.
    private func expandPrefix(_ prefix: String) -> [String] {
        var results: [String] = []
        var seen = Set<String>()
        
        if let mapped = PinyinLexicon.initialExpansions[prefix] {
            for s in mapped where !seen.contains(s) {
                seen.insert(s)
                results.append(s)
            }
        }
        
        if PinyinLexicon.allSyllables.contains(prefix) && !seen.contains(prefix) {
            seen.insert(prefix)
            results.insert(prefix, at: 0)
        }
        
        // Also find all syllables starting with prefix
        for s in Self.sortedAllSyllables where s.hasPrefix(prefix) && !seen.contains(s) {
            seen.insert(s)
            results.append(s)
        }
        return results
    }
    
    /// Generates fuzzy pinyin variants for a syllable when fuzzy pinyin is enabled.
    private func fuzzySyllableVariants(_ s: String) -> [String] {
        let settings = AetherSettings.shared.snapshot
        guard settings.isFuzzyPinyinEnabled else { return [] }
        let rules = settings.fuzzyPinyinRules
        guard !rules.isEmpty else { return [] }
        var variants: [String] = []
        var seen = Set<String>([s])

        // Initial consonant fuzzy: zh <-> z, ch <-> c, sh <-> s, l <-> n, f <-> h, r <-> l
        var initialVariants: [String] = [s]
        if rules.contains(.zhZ) {
            if s.hasPrefix("zh") {
                initialVariants.append("z" + s.dropFirst(2))
            } else if s.hasPrefix("z") {
                initialVariants.append("zh" + s.dropFirst(1))
            }
        }
        if rules.contains(.chC) {
            if s.hasPrefix("ch") {
                initialVariants.append("c" + s.dropFirst(2))
            } else if s.hasPrefix("c") {
                initialVariants.append("ch" + s.dropFirst(1))
            }
        }
        if rules.contains(.shS) {
            if s.hasPrefix("sh") {
                initialVariants.append("s" + s.dropFirst(2))
            } else if s.hasPrefix("s") {
                initialVariants.append("sh" + s.dropFirst(1))
            }
        }
        if rules.contains(.lN) {
            if s.hasPrefix("l") {
                initialVariants.append("n" + s.dropFirst(1))
            } else if s.hasPrefix("n") {
                initialVariants.append("l" + s.dropFirst(1))
            }
        }
        if rules.contains(.fH) {
            if s.hasPrefix("f") {
                initialVariants.append("h" + s.dropFirst(1))
            } else if s.hasPrefix("h") {
                initialVariants.append("f" + s.dropFirst(1))
            }
        }
        if rules.contains(.rL) {
            if s.hasPrefix("r") {
                initialVariants.append("l" + s.dropFirst(1))
            } else if s.hasPrefix("l") {
                initialVariants.append("r" + s.dropFirst(1))
            }
        }

        func appendIfValid(_ candidate: String) {
            if PinyinLexicon.allSyllables.contains(candidate), seen.insert(candidate).inserted {
                variants.append(candidate)
            }
        }

        // Final nasal fuzzy: ian <-> iang, uan <-> uang, an <-> ang, en <-> eng, in <-> ing
        for v in initialVariants {
            appendIfValid(v)
            if v.hasSuffix("iang") {
                if rules.contains(.ianIang) { appendIfValid(String(v.dropLast(1))) }
            } else if v.hasSuffix("ian") {
                if rules.contains(.ianIang) { appendIfValid(v + "g") }
            } else if v.hasSuffix("uang") {
                if rules.contains(.uanUang) { appendIfValid(String(v.dropLast(1))) }
            } else if v.hasSuffix("uan") {
                if rules.contains(.uanUang) { appendIfValid(v + "g") }
            } else if v.hasSuffix("ang") {
                if rules.contains(.anAng) { appendIfValid(String(v.dropLast(1))) }
            } else if v.hasSuffix("an") {
                if rules.contains(.anAng) { appendIfValid(v + "g") }
            } else if v.hasSuffix("eng") {
                if rules.contains(.enEng) { appendIfValid(String(v.dropLast(1))) }
            } else if v.hasSuffix("en") {
                if rules.contains(.enEng) { appendIfValid(v + "g") }
            } else if v.hasSuffix("ing") {
                if rules.contains(.inIng) { appendIfValid(String(v.dropLast(1))) }
            } else if v.hasSuffix("in") {
                if rules.contains(.inIng) { appendIfValid(v + "g") }
            }
        }
        return variants
    }

    private static func normalizeUe(_ syllable: String) -> String {
        syllable.replacingOccurrences(of: "lve", with: "lue").replacingOccurrences(of: "nve", with: "nue")
    }

    private static func syllable(_ syllable: String, matches token: SyllableToken) -> Bool {
        let normSyl = normalizeUe(syllable)
        let normTok = normalizeUe(token.text)
        return token.isComplete ? (normSyl == normTok) : normSyl.hasPrefix(normTok)
    }

    private static func syllables(_ entrySyllables: [String], match tokens: [SyllableToken]) -> Bool {
        guard entrySyllables.count == tokens.count else { return false }
        return zip(entrySyllables, tokens).allSatisfy { syllable($0, matches: $1) }
    }

    private static func wordMatchesMixedTokens(_ word: String, tokens: [SyllableToken]) -> Bool {
        let chars = Array(word)
        guard chars.count == tokens.count else { return false }
        return zip(chars, tokens).allSatisfy { char, token in
            PinyinContext.characterReadings(char).contains { syllable($0, matches: token) }
        }
    }
    
    private static let rareStandaloneSyllables: Set<String> = [
        "ng", "hm", "hng", "m", "n", "eng", "den", "nou", "chua", "kei", "tei", "zei", "nia", "yo", "ei", "bong", "cei", "din", "fiao"
    ]

    /// Precomputed 1-syllable -> 2-syllable vowel-glide splits for lattice decoding (e.g. xian -> xi + an, qie -> qi + e).
    private static let syllableSplits: [String: [(String, String)]] = {
        let vowels: Set<Character> = ["a", "e", "o"]
        let glides: Set<Character> = ["i", "u", "v"]
        var map: [String: [(String, String)]] = [:]
        for syl in PinyinLexicon.allSyllables where syl.count >= 3 {
            let chars = Array(syl)
            for k in 2..<chars.count {
                let s1 = String(chars[0..<k])
                let s2 = String(chars[k..<chars.count])
                if let c1 = s1.last, let c2 = s2.first,
                   glides.contains(c1), vowels.contains(c2),
                   PinyinLexicon.allSyllables.contains(s1),
                   PinyinLexicon.allSyllables.contains(s2),
                   !rareStandaloneSyllables.contains(s1),
                   !rareStandaloneSyllables.contains(s2) {
                    map[syl, default: []].append((s1, s2))
                }
            }
        }
        return map
    }()

    /// Dynamic Programming Sentence Composer over a syllable lattice backed by `LanguageModel`.
    /// Supports 1<->2 vowel-glide splits (`woquxian` -> `我去西安`), nasal boundary re-attachment
    /// (`yange` -> `严格`, `xiangei` -> `献给`, `woquhunan` -> `我去湖南`), erhua suffixes,
    /// and bounded full-sentence fuzzy pinyin decoding when enabled.
    private func composeSentences(tokens: [SyllableToken]) -> [String] {
        // Never synthesize whole sentences when intermediate tokens are isolated incomplete consonants (typos/mashing).
        guard tokens.count >= 2, tokens.count <= 24, tokens.dropLast().allSatisfy(\.isComplete) else { return [] }

        let fuzzyEnabled = AetherSettings.shared.isFuzzyPinyinEnabled
        let tokenCount = tokens.count
        var adj: [[(nextNode: Int, syllable: String, isComplete: Bool, isSplit: Bool, fuzzyPenalty: Double)]] = Array(repeating: [], count: tokenCount + 1)
        var topo: [Int] = []
        topo.reserveCapacity(tokenCount * 3 + 1)

        let vowelStarts: Set<Character> = ["a", "e", "o", "i", "u"]

        for i in 0..<tokenCount {
            topo.append(i)
            let tok = tokens[i]
            adj[i].append((i + 1, tok.text, tok.isComplete, false, 0.0))

            // Bounded fuzzy syllable edges (active only when user explicitly enables Fuzzy Pinyin)
            if fuzzyEnabled && tok.isComplete {
                for fSyl in fuzzySyllableVariants(tok.text).prefix(2) {
                    adj[i].append((i + 1, fSyl, true, false, 45.0))
                }
            }

            // 1->2 vowel-glide splits (e.g. xian -> xi + an)
            if tok.isComplete, let splits = Self.syllableSplits[tok.text] {
                for (s1, s2) in splits {
                    let mid = adj.count
                    adj.append([(i + 1, s2, true, true, 0.0)])
                    adj[i].append((mid, s1, true, true, 0.0))
                    topo.append(mid)
                }
            }

            // 2->2 nasal boundary re-attachment (e.g. yang+e -> yan+ge, xiang+ei -> xian+gei, hun+an -> hu+nan)
            if i + 1 < tokenCount, tok.isComplete, tokens[i + 1].isComplete {
                let nextText = tokens[i + 1].text
                if tok.text.hasSuffix("ng"), tok.text.count >= 3,
                   let firstChar = nextText.first, vowelStarts.contains(firstChar) {
                    let s1 = String(tok.text.dropLast())
                    let s2 = "g" + nextText
                    if PinyinLexicon.allSyllables.contains(s1),
                       PinyinLexicon.allSyllables.contains(s2),
                       !Self.rareStandaloneSyllables.contains(s1),
                       !Self.rareStandaloneSyllables.contains(s2) {
                        let mid = adj.count
                        adj.append([(i + 2, s2, true, true, 0.0)])
                        adj[i].append((mid, s1, true, true, 0.0))
                        topo.append(mid)
                    }
                } else if tok.text.hasSuffix("n"), !tok.text.hasSuffix("ng"), tok.text.count >= 3,
                          let firstChar = nextText.first, vowelStarts.contains(firstChar) {
                    let s1 = String(tok.text.dropLast())
                    let s2 = "n" + nextText
                    if PinyinLexicon.allSyllables.contains(s1),
                       PinyinLexicon.allSyllables.contains(s2),
                       !Self.rareStandaloneSyllables.contains(s1),
                       !Self.rareStandaloneSyllables.contains(s2) {
                        let mid = adj.count
                        adj.append([(i + 2, s2, true, true, 0.0)])
                        adj[i].append((mid, s1, true, true, 0.0))
                        topo.append(mid)
                    }
                }
            }
        }
        topo.append(tokenCount)

        func collectSpans(from startNode: Int) -> [(endNode: Int, syllables: [(text: String, isComplete: Bool)], fuzzyPenalty: Double)] {
            var results: [(Int, [(String, Bool)], Double)] = []
            var stack: [(String, Bool)] = []
            func dfs(_ node: Int, _ fuzzyHops: Int, _ penalty: Double) {
                if !stack.isEmpty {
                    results.append((node, stack, penalty))
                }
                if stack.count == 7 || results.count >= 96 { return }
                for edge in adj[node] {
                    if !edge.isComplete && edge.nextNode != tokenCount { continue }
                    let nextFuzzy = fuzzyHops + (edge.fuzzyPenalty > 0 ? 1 : 0)
                    if nextFuzzy > 2 { continue }
                    stack.append((edge.syllable, edge.isComplete))
                    dfs(edge.nextNode, nextFuzzy, penalty + edge.fuzzyPenalty)
                    stack.removeLast()
                    if results.count >= 96 { return }
                }
            }
            dfs(startNode, 0, 0.0)
            return results
        }

        struct Path {
            let text: String
            let lastWord: String
            let score: Double
            let nonUserScore: Double
            let hasPhrase: Bool
            let allGrammarChars: Bool
        }

        let lm = LanguageModel.shared
        let enabledDomains = AetherSettings.shared.enabledDomainLexicons
        let literaryPriority = AetherSettings.shared.isLiteraryPriorityEnabled
        let beamWidth = 14
        var beams: [[Path]] = Array(repeating: [], count: adj.count)
        beams[0] = [Path(text: "", lastWord: "", score: 0.0, nonUserScore: 0.0, hasPhrase: false, allGrammarChars: true)]

        for uNode in topo {
            if beams[uNode].isEmpty { continue }
            beams[uNode].sort {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.text < $1.text
            }
            var deduped: [Path] = []
            deduped.reserveCapacity(beamWidth)
            var stateIndexByKey: [String: Int] = [:]
            for item in beams[uNode] {
                let stateKey = "\(item.text)\t\(item.lastWord)"
                if let idx = stateIndexByKey[stateKey] {
                    let old = deduped[idx]
                    deduped[idx] = Path(
                        text: old.text,
                        lastWord: old.lastWord,
                        score: old.score,
                        nonUserScore: max(old.nonUserScore, item.nonUserScore),
                        hasPhrase: old.hasPhrase || item.hasPhrase,
                        allGrammarChars: old.allGrammarChars || item.allGrammarChars
                    )
                } else {
                    if deduped.count >= beamWidth { continue }
                    stateIndexByKey[stateKey] = deduped.count
                    deduped.append(item)
                }
            }
            beams[uNode] = deduped
            if uNode == tokenCount { break }

            for (vNode, sylSeq, fuzzyPenalty) in collectSpans(from: uNode) {
                let span = sylSeq.count
                guard let last = sylSeq.last else { continue }
                if span == 1 && !last.isComplete && tokenCount > 2 { continue }
                if span == 1 && last.text == "r" { continue }

                let prefix = sylSeq.dropLast().map(\.text).joined()
                let endings = last.isComplete ? [last.text] : Array(expandPrefix(last.text).prefix(8))
                var edges: [(word: String, score: Double, nonUserScore: Double, isPhrase: Bool, isGrammarChar: Bool)] = []

                for (expansionRank, ending) in endings.enumerated() {
                    let key = prefix + ending
                    if span == 1 && tokenCount >= 2 && Self.rareStandaloneSyllables.contains(key) { continue }
                    let userWords = userLexicon.preferredWords(for: key)
                    let userSet = Set(userWords)

                    if span == 1 {
                        var candidates1: [String] = []
                        var seen1 = Set<String>()
                        for w in userWords where w.count == 1 && seen1.insert(w).inserted {
                            candidates1.append(w)
                        }
                        if let common = PinyinLexicon.sentenceSingleCharMap[key], seen1.insert(common).inserted {
                            candidates1.append(common)
                        }
                        if let freqChars = PinyinLexicon.syllablesChars[key] {
                            for ch in freqChars.prefix(4) where seen1.insert(ch).inserted {
                                candidates1.append(ch)
                            }
                        }
                        for ch in candidates1 {
                            guard !userLexicon.isForgotten(ch, for: key) else { continue }
                            let unigram = lm.unigramScore(for: ch)
                            let expansionPenalty = last.isComplete ? 0.0 : Double(expansionRank * 4 + span * 5)
                            let baseScore = unigram - expansionPenalty - fuzzyPenalty
                            var userBonus = 0.0
                            if userSet.contains(ch) {
                                let count = userLexicon.selectionCount(ch, for: key)
                                let learned = count > 0 ? log1p(Double(count)) * 25.0 : 0.0
                                let isPinned = userLexicon.isPinned(ch, for: key)
                                let pinned = isPinned ? 250.0 : 0.0
                                let explicit = (!isPinned && userLexicon.isExplicitPreference(ch, for: key)) ? 200.0 : 0.0
                                userBonus = learned + pinned + explicit
                            }
                            let isGrammar = PinyinLexicon.sentenceSingleCharMap[key] == ch
                            edges.append((ch, baseScore + userBonus, baseScore, false, isGrammar))
                        }
                    } else {
                        var words: [String] = []
                        var seenW = Set<String>()
                        for w in userWords where w.count == span && seenW.insert(w).inserted {
                            words.append(w)
                        }
                        if let common = PinyinLexicon.phrases(for: key) {
                            for w in common.prefix(12) where w.count == span && seenW.insert(w).inserted {
                                words.append(w)
                            }
                        }
                        if let places = PinyinLexicon.builtinPlacePhrases[key] {
                            for w in places where w.count == span && seenW.insert(w).inserted {
                                words.append(w)
                            }
                        }
                        if let core = PinyinLexicon.builtinCorePhrases[key] {
                            for w in core where w.count == span && seenW.insert(w).inserted {
                                words.append(w)
                            }
                        }
                        var domainTierMap: [String: (tier: Int, domain: DomainLexiconMask)] = [:]
                        if !enabledDomains.isEmpty, last.isComplete, span >= 2, span <= 4,
                           (words.isEmpty || literaryPriority) {
                            let domainRows = domainLexicon.exactMatches(
                                forPinyin: key,
                                domains: enabledDomains,
                                literaryPriority: literaryPriority,
                                limit: 3
                            )
                            for entry in domainRows where entry.word.count == span {
                                domainTierMap[entry.word] = (entry.tier, entry.domain)
                                if seenW.insert(entry.word).inserted {
                                    words.append(entry.word)
                                }
                            }
                        }

                        var validRank = 0
                        for word in words {
                            guard !userLexicon.isForgotten(word, for: key) else { continue }
                            let rank = validRank
                            validRank += 1
                            var unigram = lm.unigramScore(for: word)
                            let isOOV = (span == 2 && unigram <= -679.0) || (span == 3 && unigram <= -729.0) || (span >= 4 && unigram <= -779.0)
                            if rank == 0 && isOOV {
                                let charScores = word.map { lm.unigramScore(for: String($0)) }
                                if !charScores.isEmpty && charScores.allSatisfy({ $0 >= -450.0 }) {
                                    let avgChar = charScores.reduce(0.0, +) / Double(charScores.count)
                                    unigram = max(unigram, min(-540.0, avgChar - 160.0))
                                }
                            }
                            if let dInfo = domainTierMap[word], isOOV {
                                let isLit = !dInfo.domain.intersection(.literary).isEmpty
                                if span >= 4 && dInfo.tier == 1 {
                                    unigram = max(unigram, (literaryPriority && isLit) ? -340.0 : -430.0)
                                } else if dInfo.tier == 1 {
                                    unigram = max(unigram, (literaryPriority && isLit) ? -380.0 : -520.0)
                                } else if span >= 3 && dInfo.tier == 2 {
                                    unigram = max(unigram, -560.0)
                                }
                            }
                            let cohesion = Double(span - 1) * 65.0
                            let rankPenalty = Double(rank) * 1.5
                            let expansionPenalty = last.isComplete ? 0.0 : Double(expansionRank * 4 + span * 5)
                            let baseScore = unigram + cohesion - rankPenalty - expansionPenalty - fuzzyPenalty

                            var userBonus = 0.0
                            if userSet.contains(word) {
                                let count = userLexicon.selectionCount(word, for: key)
                                let learned = count > 0 ? log1p(Double(count)) * 25.0 : 0.0
                                let isPinned = userLexicon.isPinned(word, for: key)
                                let pinned = isPinned ? 250.0 : 0.0
                                let explicit = (!isPinned && userLexicon.isExplicitPreference(word, for: key)) ? 250.0 : 0.0
                                userBonus = learned + pinned + explicit
                            }
                            let isPhrase = last.isComplete || vNode == tokenCount
                            edges.append((word, baseScore + userBonus, baseScore, isPhrase, false))
                        }
                    }
                }

                guard !edges.isEmpty else { continue }
                edges.sort { $0.score > $1.score }
                var topEdges = Array(edges.prefix(6))
                if edges.count > 6 {
                    var personalizedTargets = Set<String>()
                    for path in beams[uNode] where !path.lastWord.isEmpty {
                        for follower in userLexicon.preferredFollowers(after: path.lastWord) {
                            personalizedTargets.insert(follower)
                        }
                    }
                    if !personalizedTargets.isEmpty {
                        for edge in edges.dropFirst(6) where personalizedTargets.contains(edge.word) {
                            topEdges.append(edge)
                        }
                    }
                }

                for path in beams[uNode] {
                    for edge in topEdges {
                        let staticBonus = lm.bigramBonus(prev: path.lastWord, next: edge.word)
                        let personalBonus = userLexicon.bigramBonus(prev: path.lastWord, next: edge.word)
                        beams[vNode].append(Path(
                            text: path.text + edge.word,
                            lastWord: edge.word,
                            score: path.score + edge.score + staticBonus + personalBonus,
                            nonUserScore: path.nonUserScore + edge.nonUserScore + staticBonus,
                            hasPhrase: path.hasPhrase || edge.isPhrase,
                            allGrammarChars: path.allGrammarChars && edge.isGrammarChar
                        ))
                    }
                }
            }
        }

        // Reject paths made purely by gluing 3+ unrelated single-character fallbacks (e.g. "后米娜" for "houmina").
        let completed = beams[tokenCount]
            .filter { $0.hasPhrase || $0.allGrammarChars }
            .sorted { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
        guard let best = completed.first else { return [] }
        let bestNonUser = completed.map(\.nonUserScore).max() ?? best.nonUserScore
        let floorScore = min(best.score - 140.0, bestNonUser - 140.0)

        var results: [String] = []
        var seen = Set<String>()
        for path in completed where path.score >= floorScore {
            if seen.insert(path.text).inserted {
                results.append(path.text)
                if results.count >= 5 { break }
            }
        }
        return results
    }

    /// Pure Chinese pinyin solver callback for `EnglishMixEngine.segmentMixedCandidates`.
    /// Returns `nil` when `slice` cannot be decoded as full Chinese pinyin.
    private func solvePurePinyin(_ slice: String) -> String? {
        let clean = slice.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        if PinyinLexicon.allSyllables.contains(clean) {
            guard !Self.rareStandaloneSyllables.contains(clean) else { return nil }
            return PinyinLexicon.sentenceSingleCharMap[clean] ?? PinyinLexicon.syllablesChars[clean]?.first
        }
        if let phrase = PinyinLexicon.phrases(for: clean)?.first {
            return phrase
        }
        let tokens = segmentTokens(rawInput: clean)
        guard tokens.count >= 2,
              tokens.allSatisfy(\.isComplete),
              !tokens.contains(where: { Self.rareStandaloneSyllables.contains($0.text) }) else {
            return nil
        }
        return composeSentences(tokens: tokens).first
    }

    /// Generates typo-corrected pinyin keys for common transpositions, missing vowels, and double-tapped consonants.
    private func typoCorrectedKeys(for stripped: String) -> [String] {
        guard stripped.count >= 3, stripped.count <= 24 else { return [] }
        var corrected: [String] = []
        var seen: Set<String> = [stripped]
        func push(_ candidate: String) {
            if !candidate.isEmpty, seen.insert(candidate).inserted {
                corrected.append(candidate)
            }
        }

        // 1. Common vowel/nasal transpositions & missing-vowel repairs
        let replacements: [(String, String)] = [
            ("jintain", "jintian"),
            ("xainzai", "xianzai"),
            ("wneti", "wenti"),
            ("wnag", "wang"),
            ("wneg", "weng"),
            ("shemm", "shenm"),
            ("zhne", "zhen"),
            ("shne", "shen"),
            ("chne", "chen"),
            ("mne", "men"),
            ("bne", "ben"),
            ("pne", "pen"),
            ("fne", "fen"),
            ("yuo", "you"),
            ("jui", "jiu"),
            ("xui", "xiu"),
            ("qui", "qiu"),
            ("lui", "liu"),
            ("nui", "niu"),
            ("mui", "miu"),
            ("hau", "hao"),
            ("gau", "gao"),
            ("kau", "kao"),
            ("shau", "shao"),
            ("zhau", "zhao"),
            ("ina", "ian"),
            ("ain", "ian"),
            ("neg", "eng"),
            ("egn", "eng"),
            ("nag", "ang"),
            ("agn", "ang"),
            ("ign", "ing"),
            ("ogn", "ong"),
            ("una", "uan"),
            ("aun", "uan"),
            ("shn", "shen"),
            ("zhn", "zhen"),
            ("chn", "chen"),
            ("mg", "ng"),
            ("uen", "un"),
            ("iou", "iu"),
            ("uei", "ui")
        ]
        for (typo, fix) in replacements where stripped.contains(typo) {
            push(stripped.replacingOccurrences(of: typo, with: fix))
        }

        // 1b. Impossible digraph transpositions (no Mandarin pinyin syllable ends with 'h')
        let vowels = Set("aeiouv")
        if stripped.contains(where: { vowels.contains($0) }) {
            for (typo, fix) in [("hz", "zh"), ("hs", "sh"), ("hc", "ch")] where stripped.contains(typo) {
                push(stripped.replacingOccurrences(of: typo, with: fix))
            }
        }

        // 1c. High-frequency dropped-letter typos
        let exactOrContainedDrops: [(String, String)] = [
            ("zhge", "zhege"),
            ("zheg", "zhege"),
            ("sheme", "shenme"),
            ("zenm", "zenme"),
            ("zhem", "zheme")
        ]
        for (typo, fix) in exactOrContainedDrops {
            if stripped == typo {
                push(fix)
            } else if typo.count >= 4, stripped.contains(typo), !stripped.contains(fix) {
                push(stripped.replacingOccurrences(of: typo, with: fix))
            }
        }

        // 2. Trailing redundant nasal after 'uo' (e.g. "gongzuong" -> "gongzuo")
        if stripped.hasSuffix("uong") {
            push(String(stripped.dropLast(2)))
        }

        // 3. Double-tapped consonant deduplication (e.g. "rangnni" -> "rangni", "hhaosha" -> "haosha")
        let chars = Array(stripped)
        let nonCodaConsonants = Set("bpmfdtlkhjqxzcsyw")
        let allConsonants = Set("bpmfdtnlgkhjqxrzcsyw")
        for i in 0..<(chars.count - 1) where chars[i] == chars[i + 1] {
            let hasFollowingVowel = (i + 2 < chars.count) && vowels.contains(chars[i + 2])
            let isNonCodaDouble = nonCodaConsonants.contains(chars[i]) && hasFollowingVowel
            let isPostConsonantNasalDouble = (chars[i] == "n" || chars[i] == "g") && i > 0 && allConsonants.contains(chars[i - 1]) && hasFollowingVowel
            if isNonCodaDouble || isPostConsonantNasalDouble {
                var dedup = chars
                dedup.remove(at: i + 1)
                push(String(dedup))
            }
        }

        // 4. Bounded QWERTY spatial adjacent-key single-slip repair (e.g. "nohao" -> "nihao",
        //    "woxiamg" -> "woxiang", "zhomgguo" -> "zhongguo", "shijiam" -> "shijian", "chrngxu" -> "chengxu").
        //    Strictly guarded: only fires when deterministic rules found nothing, input contains vowels,
        //    is not pure Jianpin or live mid-typing prefix, and has a broken/rare syllable token.
        if corrected.isEmpty, stripped.count >= 4, stripped.count <= 14,
           stripped.contains(where: { vowels.contains($0) }),
           PinyinLexicon.commonAbbreviations[stripped] == nil,
           PinyinLexicon.weightedAbbreviations(for: stripped) == nil {
            let rawTokens = segmentTokens(rawInput: stripped)
            let isPureInitials = rawTokens.count >= 2 && rawTokens.allSatisfy { !$0.isComplete || $0.text.count == 1 }
            let hasBrokenToken = rawTokens.isEmpty || rawTokens.contains(where: { !$0.isComplete || Self.rareStandaloneSyllables.contains($0.text) })
            if !isPureInitials, hasBrokenToken {
                var isLiveMidTypingPrefix = false
                if rawTokens.count >= 2,
                   rawTokens.dropLast().allSatisfy({ $0.isComplete && !Self.rareStandaloneSyllables.contains($0.text) }),
                   let lastTok = rawTokens.last, !lastTok.isComplete {
                    let prefixJoined = rawTokens.dropLast().map(\.text).joined()
                    for exp in expandPrefix(lastTok.text).prefix(4) {
                        if PinyinLexicon.phrases(for: prefixJoined + exp) != nil {
                            isLiveMidTypingPrefix = true
                            break
                        }
                    }
                }
                if !isLiveMidTypingPrefix {
                    let lm = LanguageModel.shared
                    var scored: [(key: String, score: Double)] = []
                    var tried = Set<String>([stripped])
                    for idx in 0..<chars.count {
                        guard let neighbors = Self.qwertyNeighbors[chars[idx]] else { continue }
                        for repl in neighbors {
                            var mutated = chars
                            mutated[idx] = repl
                            let candidate = String(mutated)
                            guard tried.insert(candidate).inserted else { continue }
                            if let topWord = PinyinLexicon.builtinPreferredFirstPhrases[candidate]?.first
                                ?? PinyinLexicon.builtinCorePhrases[candidate]?.first
                                ?? PinyinLexicon.builtinPlacePhrases[candidate]?.first
                                ?? PinyinLexicon.phrases(for: candidate)?.first,
                               topWord.count >= 2 {
                                let score = lm.unigramScore(for: topWord)
                                if score >= -520.0 {
                                    scored.append((candidate, score))
                                }
                            }
                        }
                    }
                    scored.sort { $0.score == $1.score ? $0.key < $1.key : $0.score > $1.score }
                    for item in scored.prefix(2) {
                        push(item.key)
                    }
                }
            }
        }
        return corrected
    }

    /// Compact QWERTY keyboard spatial neighbor map for single-key adjacent slip recovery.
    private static let qwertyNeighbors: [Character: [Character]] = [
        "a": ["s", "q", "w"],
        "b": ["n", "v"],
        "c": ["v", "x"],
        "d": ["s", "f", "e"],
        "e": ["r", "w"],
        "f": ["g", "d"],
        "g": ["h", "f"],
        "h": ["g", "j"],
        "i": ["o", "u"],
        "j": ["k", "h"],
        "k": ["j", "l"],
        "l": ["k"],
        "m": ["n"],
        "n": ["m", "b"],
        "o": ["i", "p"],
        "p": ["o"],
        "q": ["w"],
        "r": ["e", "t"],
        "s": ["a", "d", "w"],
        "t": ["r", "y"],
        "u": ["i", "y"],
        "v": ["c", "b"],
        "w": ["q", "e"],
        "x": ["z", "c"],
        "y": ["u", "t"],
        "z": ["x"]
    ]

    /// Queries candidate list for given raw pinyin buffer.
    public func query(rawInput: String, precedingText: String = "") -> [Candidate] {
        let input = rawInput.lowercased().replacingOccurrences(of: "ü", with: "v").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return [] }
        
        let fullInputCount = input.count
        let lm = LanguageModel.shared
        var seenWords = Set<String>()
        var candidates: [Candidate] = []
        
        func addCandidate(word: String, comment: String? = nil, pinyin: String? = nil, isVMode: Bool = false, consumedLength: Int = 0) {
            let reading = pinyin ?? String(input.prefix(consumedLength > 0 ? consumedLength : fullInputCount))
            guard !word.isEmpty, !seenWords.contains(word), !userLexicon.isForgotten(word, for: reading) else { return }
            seenWords.insert(word)
            candidates.append(
                Candidate(
                    text: word,
                    comment: comment,
                    pinyin: pinyin,
                    isVMode: isVMode,
                    consumedInputLength: consumedLength == 0 ? fullInputCount : consumedLength
                )
            )
        }

        func insertCandidate(word: String, comment: String? = nil, pinyin: String? = nil, isVMode: Bool = false, consumedLength: Int = 0, at index: Int) {
            let reading = pinyin ?? String(input.prefix(consumedLength > 0 ? consumedLength : fullInputCount))
            guard !word.isEmpty, !seenWords.contains(word), !userLexicon.isForgotten(word, for: reading) else { return }
            seenWords.insert(word)
            candidates.insert(
                Candidate(
                    text: word,
                    comment: comment,
                    pinyin: pinyin,
                    isVMode: isVMode,
                    consumedInputLength: consumedLength == 0 ? fullInputCount : consumedLength
                ),
                at: max(0, min(index, candidates.count))
            )
        }
        
        let stripped = input.replacingOccurrences(of: "'", with: "")
        let hasExplicitApostrophe = input.contains("'")
        let englishMixEnabled = AetherSettings.shared.isEnglishMixEnabled
        let enabledDomains = AetherSettings.shared.enabledDomainLexicons
        let literaryPriority = AetherSettings.shared.isLiteraryPriorityEnabled
        
        // Context comes from the text immediately before this composition only.
        // First promote personally learned bigram followers whose reading matches `stripped`.
        let ctxSuffix = PinyinContext.suffix(precedingText)
        if !ctxSuffix.isEmpty {
            let validForReading: Set<String> = {
                var set = Set(PinyinLexicon.phrases(for: stripped) ?? [])
                if let chars = PinyinLexicon.syllablesChars[stripped] {
                    set.formUnion(chars)
                }
                set.formUnion(userLexicon.preferredWords(for: stripped))
                return set
            }()
            if !validForReading.isEmpty {
                for len in stride(from: ctxSuffix.count, through: 1, by: -1) {
                    let prevWord = String(ctxSuffix.suffix(len))
                    for follower in userLexicon.preferredFollowers(after: prevWord) where validForReading.contains(follower) {
                        addCandidate(word: follower)
                    }
                }
            }
        }
        for word in PinyinContext.continuations(
            input: input,
            precedingText: precedingText,
            domainLexicon: domainLexicon,
            enabledDomains: enabledDomains
        ) {
            addCandidate(word: word)
        }

        // 0. User-learned / custom phrases highest priority
        for userWord in userLexicon.preferredWords(for: stripped) {
            addCandidate(word: userWord)
        }
        let userAndContextCount = candidates.count

        // 0-mix. Exact built-in mixed CJK+English phrase (e.g. bzhan -> B站, upzhu -> UP主)
        // and high-priority canonical English words (e.g. ok -> OK, app -> App, deepseek -> DeepSeek)
        var exactEnglishMatches: [EnglishMixEngine.EnglishMatch] = []
        var promotedEnglishPreferFirst = false
        var hasMixedExactPhrase = false
        if englishMixEnabled {
            if !hasExplicitApostrophe, let mixedExact = EnglishMixEngine.shared.mixedPhraseMatch(for: stripped) {
                addCandidate(word: mixedExact)
                hasMixedExactPhrase = true
            }
            exactEnglishMatches = EnglishMixEngine.shared.exactMatches(for: stripped)
            if let topEnglish = exactEnglishMatches.first, topEnglish.preferFirst {
                let isCoreChinese = PinyinLexicon.builtinCorePhrases[stripped]?.contains(where: { $0.count >= 2 }) == true
                let isSingleSyllable = !hasExplicitApostrophe
                    && PinyinLexicon.initialExpansions[stripped] == nil
                    && PinyinLexicon.syllablesChars[stripped] != nil
                let isAbbreviation = PinyinLexicon.commonAbbreviations[stripped] != nil
                let topChineseScore = PinyinLexicon.phrases(for: stripped)?.first.map {
                    $0.count >= 2 ? lm.unigramScore(for: $0) : -800.0
                } ?? -800.0
                let isDominantChinese = isCoreChinese || isSingleSyllable || isAbbreviation || topChineseScore > -450.0
                if !isDominantChinese {
                    addCandidate(word: topEnglish.text, comment: "英")
                    promotedEnglishPreferFirst = true
                }
            }
        }
        
        // 1. Exact syllable & 51 single/double-syllable collisions + direct phrase lexicon match
        var matchedDirectLexicon = false
        var matchedDirectDomainExact = false
        let exactPhraseTop = PinyinLexicon.phrases(for: stripped)?.first(where: { $0.count >= 2 })
        let domainExactEntries: [DomainLexiconEntry] = enabledDomains.isEmpty
            ? []
            : domainLexicon.exactMatches(
                forPinyin: stripped,
                domains: enabledDomains,
                literaryPriority: literaryPriority,
                limit: 16
            )

        if !hasExplicitApostrophe, PinyinLexicon.initialExpansions[stripped] == nil,
           let characters = PinyinLexicon.syllablesChars[stripped] {
            matchedDirectLexicon = true
            var collisionPhrases = (PinyinLexicon.phrases(for: stripped) ?? []).filter { $0.count >= 2 }
            var collisionSeen = Set(collisionPhrases)
            for entry in domainExactEntries where entry.word.count >= 2 && entry.tier <= 2 && collisionSeen.insert(entry.word).inserted {
                collisionPhrases.append(entry.word)
            }
            if !collisionPhrases.isEmpty {
                for character in characters.prefix(4) { addCandidate(word: character) }
                for phrase in collisionPhrases.prefix(6) { addCandidate(word: phrase) }
                for character in characters.dropFirst(4) { addCandidate(word: character) }
                for phrase in collisionPhrases.dropFirst(6) { addCandidate(word: phrase) }
            } else {
                for character in characters { addCandidate(word: character) }
            }
        }

        // In Literary Priority mode, surface tier-1 classical/poetry matches ahead of general modern phrases (multi-syllable).
        let isSingleSyllableExact = !hasExplicitApostrophe
            && PinyinLexicon.initialExpansions[stripped] == nil
            && PinyinLexicon.syllablesChars[stripped] != nil
        if literaryPriority && !isSingleSyllableExact {
            for entry in domainExactEntries where entry.tier == 1 && !entry.domain.intersection(.literary).isEmpty {
                matchedDirectLexicon = true
                matchedDirectDomainExact = true
                addCandidate(word: entry.word)
            }
        }

        if hasExplicitApostrophe {
            if let phrases = PinyinLexicon.phrases(for: input), !phrases.isEmpty {
                matchedDirectLexicon = true
                for word in phrases {
                    addCandidate(word: word)
                }
            }
            if let phrases = PinyinLexicon.phrases(for: stripped), !phrases.isEmpty {
                matchedDirectLexicon = true
                for word in phrases where word.count >= 2 {
                    addCandidate(word: word)
                }
                for word in phrases {
                    addCandidate(word: word)
                }
            }
        } else {
            if let phrases = PinyinLexicon.phrases(for: stripped), !phrases.isEmpty {
                matchedDirectLexicon = true
                // Keep everyday high-frequency phrases at the front, then interleave tier-1 domain matches so
                // key China places / idioms / classical expressions stay visible on Page 1 without displacing #1.
                let headCount = min(6, phrases.count)
                for word in phrases.prefix(headCount) {
                    addCandidate(word: word)
                }
                if !isSingleSyllableExact {
                    for entry in domainExactEntries where entry.tier == 1 {
                        matchedDirectDomainExact = true
                        addCandidate(word: entry.word)
                    }
                }
                for word in phrases.dropFirst(headCount) {
                    addCandidate(word: word)
                }
            }
        }

        // Append remaining exact matches from built-in offline domain lexicon (China places / idioms / classical / poetry).
        if !domainExactEntries.isEmpty && !isSingleSyllableExact {
            matchedDirectLexicon = true
            matchedDirectDomainExact = true
            for entry in domainExactEntries {
                addCandidate(word: entry.word)
            }
        }
        
        // 2. High-frequency single-initial priority ("sh" -> "是" before "上海...") & Jianpin abbreviations
        if !hasExplicitApostrophe {
            switch stripped {
            case "sh": addCandidate(word: "是")
            case "zh": addCandidate(word: "这")
            case "ch": addCandidate(word: "吃")
            default: break
            }
        }
        if let abbrWords = PinyinLexicon.commonAbbreviations[stripped], !abbrWords.isEmpty {
            matchedDirectLexicon = true
            for w in abbrWords {
                addCandidate(word: w)
            }
        }
        
        // 4. Tokenize into syllables / prefixes and run sentence & phrase synthesis
        let tokens = segmentTokens(rawInput: input)
        let joined = tokens.map(\.text).joined()
        let canonicalJoinedPinyin: String? = (!joined.isEmpty && joined != stripped) ? joined : nil
        if !joined.isEmpty, let phrases = PinyinLexicon.phrases(for: joined), !phrases.isEmpty {
            matchedDirectLexicon = true
            for word in phrases {
                addCandidate(word: word, pinyin: canonicalJoinedPinyin)
            }
        }

        // 4-domain-abbr. Initial-letter abbreviations for 4-char idioms & 5-10 char classic poetry / places
        // (e.g. "yffs" -> "一帆风顺", "cqmyg" -> "床前明月光", "cfplhys" -> "长风破浪会有时").
        let isLikelyDomainAbbr = !hasExplicitApostrophe
            && !enabledDomains.isEmpty
            && stripped.count >= 4 && stripped.count <= 10
            && tokens.count >= 4
            && tokens.allSatisfy { !$0.isComplete || $0.text.count == 1 }
        if isLikelyDomainAbbr {
            let abbrEntries = domainLexicon.abbreviationMatches(
                forAbbr: stripped,
                domains: enabledDomains,
                literaryPriority: literaryPriority,
                limit: 6
            )
            if !abbrEntries.isEmpty {
                matchedDirectLexicon = true
                matchedDirectDomainExact = true
                for entry in abbrEntries {
                    addCandidate(word: entry.word)
                }
            }
        }

        // 4-typo. If no exact lexicon phrase or syllable matched, promote typo corrections
        // BEFORE synthesizing broken multi-token fallbacks.
        var matchedTypoCorrection = false
        func applyTypoCorrections(insertAtFront: Bool) {
            var insertionCursor = userAndContextCount
            for fixedKey in typoCorrectedKeys(for: stripped) {
                var addedForKey: [String] = []
                func emitTypo(_ word: String) {
                    guard !word.isEmpty, !seenWords.contains(word),
                          !userLexicon.isForgotten(word, for: input),
                          !userLexicon.isForgotten(word, for: fixedKey) else { return }
                    if insertAtFront {
                        insertCandidate(word: word, pinyin: fixedKey, at: insertionCursor)
                        insertionCursor += 1
                    } else {
                        addCandidate(word: word, pinyin: fixedKey)
                    }
                    addedForKey.append(word)
                }
                if let corePhrases = PinyinLexicon.builtinCorePhrases[fixedKey] {
                    for word in corePhrases { emitTypo(word) }
                }
                if let placePhrases = PinyinLexicon.builtinPlacePhrases[fixedKey] {
                    for word in placePhrases { emitTypo(word) }
                }
                if let phrases = PinyinLexicon.phrases(for: fixedKey) {
                    for word in phrases.prefix(6) { emitTypo(word) }
                }
                if PinyinLexicon.initialExpansions[fixedKey] == nil,
                   let chars = PinyinLexicon.syllablesChars[fixedKey] {
                    for c in chars.prefix(6) { emitTypo(c) }
                }
                let fixedTokens = segmentTokens(rawInput: fixedKey)
                if fixedTokens.count >= 2, fixedTokens.allSatisfy(\.isComplete) {
                    for composed in composeSentences(tokens: fixedTokens) {
                        emitTypo(composed)
                    }
                }
                if !addedForKey.isEmpty {
                    matchedTypoCorrection = true
                }
            }
        }

        if !matchedDirectLexicon, !hasExplicitApostrophe, !promotedEnglishPreferFirst, !hasMixedExactPhrase {
            applyTypoCorrections(insertAtFront: false)
        }

        var composedSentenceResults: [String] = []
        if !tokens.isEmpty {
            
            // 4a. If trailing token is an incomplete syllable/initial (e.g. "nih" -> ["ni", "h"], "zhongg" -> ["zhong", "g"]),
            // expand trailing prefix and match core phrases first, then general lexicon phrases!
            if !matchedTypoCorrection, tokens.count >= 2, let lastTok = tokens.last, !lastTok.isComplete {
                let prefixJoined = tokens.dropLast().map(\.text).joined()
                let expandedList = Array(expandPrefix(lastTok.text).prefix(10))
                for expanded in expandedList {
                    let candidateKey = prefixJoined + expanded
                    if let corePhrases = PinyinLexicon.builtinCorePhrases[candidateKey] {
                        for word in corePhrases {
                            addCandidate(word: word)
                        }
                    }
                }
                for expanded in expandedList {
                    let candidateKey = prefixJoined + expanded
                    if let phrases = PinyinLexicon.phrases(for: candidateKey) {
                        for word in phrases.prefix(3) {
                            addCandidate(word: word)
                        }
                    }
                }
            }
            
            // 4b. Lattice + LanguageModel Viterbi/Beam sentence composition
            if !matchedTypoCorrection, tokens.count >= 2 {
                composedSentenceResults = composeSentences(tokens: tokens)
                for composed in composedSentenceResults {
                    addCandidate(word: composed, pinyin: canonicalJoinedPinyin)
                }
            }

            // 4h. Mid-typing prefix stability (e.g. niha -> 你好, jinti/jintia -> 今天, woxia -> 我想):
            // Surface 1-2 high-frequency completion phrases in slots #2-#4 without displacing #1 exact phrase.
            if !hasExplicitApostrophe, !matchedTypoCorrection, !promotedEnglishPreferFirst,
               tokens.count >= 2, let lastTok = tokens.last, lastTok.isComplete {
                let exactTopScore = exactPhraseTop.map { lm.unigramScore(for: $0) }
                var completionPool: [(word: String, score: Double)] = []
                var seenCompletion = Set<String>()

                func considerCompletion(_ word: String) {
                    guard word.count >= 2, word.count <= 4,
                          !seenWords.contains(word),
                          seenCompletion.insert(word).inserted,
                          !userLexicon.isForgotten(word, for: stripped) else { return }
                    let score = lm.unigramScore(for: word)
                    guard score >= -450.0 else { return }
                    if let exactTopScore, score < exactTopScore + 120.0 { return }
                    completionPool.append((word, score))
                }

                let prefixJoined = tokens.dropLast().map(\.text).joined()
                for expanded in expandPrefix(lastTok.text).prefix(8) where expanded != lastTok.text {
                    let key = prefixJoined + expanded
                    if let top = PinyinLexicon.phrases(for: key)?.first {
                        considerCompletion(top)
                    }
                }
                if tokens.count >= 3 {
                    let tail2 = tokens[tokens.count - 2].text + lastTok.text
                    if validPrefixes.contains(tail2) {
                        let prefix2 = tokens.dropLast(2).map(\.text).joined()
                        for expanded in expandPrefix(tail2).prefix(6) where expanded != tail2 {
                            let key = prefix2 + expanded
                            if let top = PinyinLexicon.phrases(for: key)?.first {
                                considerCompletion(top)
                            }
                        }
                    }
                }
                if tokens.count <= 5 {
                    let acronym = tokens.map { String($0.text.prefix(1)) }.joined()
                    if let entries = PinyinLexicon.weightedAbbreviationEntries(for: acronym) {
                        for entry in entries where entry.syllables.count == tokens.count {
                            let prefixMatch = zip(entry.syllables.dropLast(), tokens.dropLast()).allSatisfy {
                                Self.syllable($0, matches: $1)
                            }
                            if prefixMatch, let lastEntrySyl = entry.syllables.last,
                               Self.normalizeUe(lastEntrySyl).hasPrefix(Self.normalizeUe(lastTok.text)),
                               Self.normalizeUe(lastEntrySyl) != Self.normalizeUe(lastTok.text) {
                                considerCompletion(entry.word)
                            }
                        }
                    }
                }

                if !completionPool.isEmpty {
                    completionPool.sort { $0.score > $1.score }
                    let insertBase = max(userAndContextCount, min(1, candidates.count))
                    var offset = 0
                    for item in completionPool.prefix(2) {
                        insertCandidate(word: item.word, at: insertBase + offset)
                        offset += 1
                    }
                }
            }

            // 4b-jianpin. Weighted corpus Jianpin and mixed initial+syllable matching (e.g. "jsj", "pyquan", "jsji", "hlwang")
            if !matchedTypoCorrection, tokens.count >= 2, tokens.count <= 5 {
                let isPureInitialInput = stripped.count >= 2 && stripped.count <= 5
                    && tokens.allSatisfy { !$0.isComplete || $0.text.count == 1 }
                let addMixedMatches = {
                    guard tokens.contains(where: { !$0.isComplete }) else { return }
                    let acronym = tokens.map { String($0.text.prefix(1)) }.joined()
                    var mixedSeen = Set<String>()
                    if let entries = PinyinLexicon.weightedAbbreviationEntries(for: acronym) {
                        for entry in entries where entry.syllables.count == tokens.count && Self.syllables(entry.syllables, match: tokens) {
                            if mixedSeen.insert(entry.word).inserted {
                                addCandidate(word: entry.word)
                            }
                        }
                    }
                    if let curated = PinyinLexicon.commonAbbreviations[acronym] {
                        for word in curated where word.count == tokens.count && !mixedSeen.contains(word) {
                            if Self.wordMatchesMixedTokens(word, tokens: tokens) {
                                mixedSeen.insert(word)
                                addCandidate(word: word)
                            }
                        }
                    }
                }
                if tokens.count < stripped.count {
                    addMixedMatches()
                    if isPureInitialInput, let words = PinyinLexicon.weightedAbbreviations(for: stripped) {
                        for word in words { addCandidate(word: word) }
                    }
                } else {
                    if isPureInitialInput, let words = PinyinLexicon.weightedAbbreviations(for: stripped) {
                        for word in words { addCandidate(word: word) }
                    }
                    addMixedMatches()
                }
            }
            
            // 4c. Single token (either complete syllable like "zhong" or initial/prefix like "n", "zh", "zho")
            if tokens.count == 1 {
                let tok = tokens[0]
                if tok.isComplete {
                    if let chars = PinyinLexicon.syllablesChars[tok.text] {
                        for c in chars {
                            addCandidate(word: c)
                        }
                    }
                    // Fuzzy single syllable characters
                    for fSyl in fuzzySyllableVariants(tok.text) {
                        if let chars = PinyinLexicon.syllablesChars[fSyl] {
                            for c in chars.prefix(4) {
                                addCandidate(word: c)
                            }
                        }
                    }
                } else {
                    // Incomplete prefix / single consonant (e.g. "n", "zh", "zho"):
                    // Show top characters and phrases from expanded syllables so Chinese candidates never vanish mid-typing!
                    let expandedSyllables = expandPrefix(tok.text)
                    for expSyl in expandedSyllables.prefix(6) {
                        if let chars = PinyinLexicon.syllablesChars[expSyl] {
                            for c in chars.prefix(3) {
                                addCandidate(word: c)
                            }
                        }
                    }
                }
            } else if tokens.count == 2 {
                // 2 tokens: check fuzzy 2-syllable phrase combinations; avoid 12 fake Cartesian combos
                let t1 = tokens[0]
                let t2 = tokens[1]
                let s1 = t1.isComplete ? t1.text : (expandPrefix(t1.text).first ?? t1.text)
                let s2 = t2.isComplete ? t2.text : (expandPrefix(t2.text).first ?? t2.text)
                
                // Check fuzzy 2-syllable phrases in lexicon
                if AetherSettings.shared.isFuzzyPinyinEnabled {
                    for f1 in [s1] + fuzzySyllableVariants(s1).prefix(2) {
                        for f2 in [s2] + fuzzySyllableVariants(s2).prefix(2) {
                            let fKey = f1 + f2
                            if fKey != joined, let phrases = PinyinLexicon.phrases(for: fKey) {
                                for w in phrases.prefix(3) {
                                    addCandidate(word: w)
                                }
                            }
                        }
                    }
                }

                let hasFullTwoCharCandidate = candidates.contains {
                    ($0.consumedInputLength == 0 || $0.consumedInputLength == fullInputCount)
                    && $0.text.count >= 2 && $0.comment != "英"
                }
                if !hasFullTwoCharCandidate, !matchedTypoCorrection, !promotedEnglishPreferFirst,
                   let c1 = PinyinLexicon.syllablesChars[s1]?.first,
                   let c2 = PinyinLexicon.syllablesChars[s2]?.first {
                    addCandidate(word: c1 + c2)
                }
            }
            
            // 4d. Partial prefix phrase candidates for multi-syllable input (e.g. "jintiantianqi" -> also offer "今天" with consumedLength = 7)
            if tokens.count >= 3 {
                for prefixCount in stride(from: min(5, tokens.count - 1), through: 2, by: -1) {
                    let prefixSlice = tokens[0..<prefixCount]
                    guard prefixSlice.allSatisfy(\.isComplete) else { continue }
                    let prefixKey = prefixSlice.map(\.text).joined()
                    let consumedLen = prefixSlice.last!.rawEndOffset
                    for w in userLexicon.preferredWords(for: prefixKey).prefix(2) {
                        addCandidate(word: w, consumedLength: consumedLen)
                    }
                    if let prefixPhrases = PinyinLexicon.phrases(for: prefixKey) {
                        for w in prefixPhrases.prefix(2) {
                            addCandidate(word: w, consumedLength: consumedLen)
                        }
                    }
                }
            }
            
            // 4e. Single characters of the first syllable for step-by-step selection
            let firstTok = tokens[0]
            let firstSyl = firstTok.isComplete ? firstTok.text : (expandPrefix(firstTok.text).first ?? firstTok.text)
            let firstConsumed = firstTok.rawEndOffset
            if let firstSyllableChars = PinyinLexicon.syllablesChars[firstSyl] {
                for c in firstSyllableChars {
                    addCandidate(word: c, consumedLength: firstConsumed)
                }
            }
        }

        // 4f-typo. Secondary typo correction if only single-char prefix fallbacks emerged
        if !matchedTypoCorrection, !matchedDirectLexicon, !hasExplicitApostrophe, !promotedEnglishPreferFirst {
            let hasFullPhraseOrSentence = candidates.contains {
                ($0.consumedInputLength == 0 || $0.consumedInputLength == fullInputCount)
                && $0.text.count >= 2 && $0.comment != "英"
            }
            if !hasFullPhraseOrSentence {
                applyTypoCorrections(insertAtFront: true)
            }
        }
        
        // Syllabic consonants such as ń must remain available without replacing
        // the normal initial-prefix behavior (n -> 你, m -> 们, etc.).
        if !hasExplicitApostrophe, PinyinLexicon.initialExpansions[stripped] != nil,
           let characters = PinyinLexicon.syllablesChars[stripped] {
            for character in characters { addCandidate(word: character) }
        }

        // 3. Fuzzy Pinyin & Sogou-style Typo Auto-Correction (syllable-level fuzzy expansion + typo normalization)
        if AetherSettings.shared.isFuzzyPinyinEnabled {
            var fuzzyKeys: [String] = []
            for (typo, corr) in [("agn", "ang"), ("egn", "eng"), ("ign", "ing"), ("ogn", "ong"), ("mg", "ng"), ("uen", "un"), ("iou", "iu"), ("uei", "ui")] {
                if stripped.contains(typo) {
                    fuzzyKeys.append(stripped.replacingOccurrences(of: typo, with: corr))
                }
            }
            if tokens.count >= 2 && tokens.count <= 4 && tokens.allSatisfy(\.isComplete) {
                let joinedTokens = tokens.map(\.text).joined()
                var combos: [String] = [""]
                for tok in tokens {
                    let alts = [tok.text] + Array(fuzzySyllableVariants(tok.text).prefix(2))
                    combos = Array(combos.flatMap { prefix in alts.map { prefix + $0 } }.prefix(16))
                }
                for key in combos where key != joinedTokens {
                    fuzzyKeys.append(key)
                }
            } else {
                let rules = AetherSettings.shared.fuzzyPinyinRules
                if stripped.contains("iang") {
                    if rules.contains(.ianIang) {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "iang", with: "ian"))
                    }
                } else if stripped.contains("ian") {
                    if rules.contains(.ianIang) {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "ian", with: "iang"))
                    }
                } else if stripped.contains("uang") {
                    if rules.contains(.uanUang) {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "uang", with: "uan"))
                    }
                } else if stripped.contains("uan") {
                    if rules.contains(.uanUang) {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "uan", with: "uang"))
                    }
                } else if rules.contains(.anAng) {
                    if stripped.contains("an") && !stripped.contains("ang") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "an", with: "ang"))
                    } else if stripped.contains("ang") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "ang", with: "an"))
                    }
                }
                if rules.contains(.enEng) {
                    if stripped.contains("en") && !stripped.contains("eng") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "en", with: "eng"))
                    } else if stripped.contains("eng") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "eng", with: "en"))
                    }
                }
                if rules.contains(.inIng) {
                    if stripped.contains("in") && !stripped.contains("ing") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "in", with: "ing"))
                    } else if stripped.contains("ing") {
                        fuzzyKeys.append(stripped.replacingOccurrences(of: "ing", with: "in"))
                    }
                }
            }

            var seenFuzzyKeys = Set<String>()
            for fKey in fuzzyKeys where seenFuzzyKeys.insert(fKey).inserted {
                if let corePhrases = PinyinLexicon.builtinCorePhrases[fKey] {
                    for word in corePhrases {
                        addCandidate(word: word)
                    }
                }
                if let phrases = PinyinLexicon.phrases(for: fKey) {
                    for word in phrases {
                        addCandidate(word: word)
                    }
                }
            }
        }

        // 4g. Mixed Chinese+English buffer segmentation (e.g. wodebug -> 我的 bug, kanppt -> 看 PPT, yongai -> 用 AI)
        let isSingleSyllableInput = !hasExplicitApostrophe && PinyinLexicon.allSyllables.contains(stripped)
        let hasValidLongChineseSentence = tokens.count >= 4
            && tokens.allSatisfy(\.isComplete)
            && !tokens.contains(where: { Self.rareStandaloneSyllables.contains($0.text) })
            && !composedSentenceResults.isEmpty
        if englishMixEnabled, stripped.count >= 3, !promotedEnglishPreferFirst, !hasMixedExactPhrase,
           !isSingleSyllableInput, !hasValidLongChineseSentence {
            let exactScore = exactPhraseTop.map { lm.unigramScore(for: $0) } ?? -800.0
            let isStrongExactChinese = matchedDirectDomainExact || (exactPhraseTop != nil && (
                exactScore > -520.0
                || PinyinLexicon.builtinCorePhrases[stripped] != nil
                || PinyinLexicon.builtinPlacePhrases[stripped] != nil
            ))
            if !isStrongExactChinese {
                let mixedCandidates = EnglishMixEngine.shared.segmentMixedCandidates(for: input) { slice in
                    self.solvePurePinyin(slice)
                }
                if !mixedCandidates.isEmpty {
                    let insertStart = (exactPhraseTop == nil || exactScore <= -650.0)
                        ? userAndContextCount
                        : min(userAndContextCount + 1, candidates.count)
                    var offset = 0
                    for mixed in mixedCandidates.prefix(2) {
                        if !seenWords.contains(mixed) && !userLexicon.isForgotten(mixed, for: input) {
                            insertCandidate(word: mixed, at: insertStart + offset)
                            offset += 1
                        }
                    }
                }
            }
        }

        candidates = CandidateRanking.merge(text: candidates, input: input)

        // Live Date / Time / Weekday / Timestamp inline candidates (WeChat-IME-style)
        if !hasExplicitApostrophe, AetherSettings.shared.isInlineDateTimeEnabled {
            let liveDT = VModeCalculator.shared.liveDateTimeCandidates(for: stripped)
            if !liveDT.isEmpty {
                var dtSlot = min(3, candidates.count)
                for dtCandidate in liveDT {
                    insertCandidate(
                        word: dtCandidate.text,
                        comment: dtCandidate.comment,
                        isVMode: true,
                        at: dtSlot
                    )
                    dtSlot += 1
                }
            }
        }

        // Insert non-preferFirst canonical English match at #2 or #3 (or #1 if no Chinese candidates exist)
        if englishMixEnabled, !promotedEnglishPreferFirst, let topEnglish = exactEnglishMatches.first {
            let slot = min(1, candidates.count)
            insertCandidate(word: topEnglish.text, comment: "英", at: slot)
        }

        // English prefix smart completion (e.g. gith -> GitHub, dock -> Docker, swif -> Swift, pyth -> Python)
        if englishMixEnabled, !hasExplicitApostrophe, !promotedEnglishPreferFirst, !hasMixedExactPhrase,
           exactEnglishMatches.isEmpty, stripped.count >= 3, !isSingleSyllableInput, !matchedDirectDomainExact {
            let exactScore = exactPhraseTop.map { lm.unigramScore(for: $0) } ?? -800.0
            let isStrongChinese = exactScore > -500.0
                || PinyinLexicon.builtinCorePhrases[stripped] != nil
                || PinyinLexicon.builtinPreferredFirstPhrases[stripped] != nil
                || PinyinLexicon.commonAbbreviations[stripped] != nil
            if !isStrongChinese {
                let prefixMatches = EnglishMixEngine.shared.prefixMatches(for: stripped, limit: 2)
                    .filter { $0.weight >= 840 }
                if !prefixMatches.isEmpty {
                    let hasFullChinesePhrase = candidates.contains {
                        ($0.consumedInputLength == 0 || $0.consumedInputLength == fullInputCount)
                        && $0.text.count >= 2 && $0.comment != "英" && !$0.isEmoji && !$0.isVMode
                    }
                    var slot = hasFullChinesePhrase
                        ? min(max(userAndContextCount + 1, 2), candidates.count)
                        : min(userAndContextCount, candidates.count)
                    for match in prefixMatches {
                        insertCandidate(word: match.text, comment: "英", at: slot)
                        slot += 1
                    }
                }
            }
        }

        // Reapply explicit preferences after Emoji interleaving; stable order for all others.
        var pinnedCandidates: [Candidate] = []
        var customCandidates: [Candidate] = []
        var otherCandidates: [Candidate] = []
        for candidate in candidates {
            let reading = String(input.prefix(candidate.consumedInputLength > 0 ? candidate.consumedInputLength : fullInputCount))
            guard !userLexicon.isForgotten(candidate.text, for: reading) else { continue }
            let consumesFullInput = candidate.consumedInputLength == 0 || candidate.consumedInputLength == fullInputCount
            if consumesFullInput, userLexicon.isPinned(candidate.text, for: reading) {
                pinnedCandidates.append(candidate)
            } else if consumesFullInput, userLexicon.isExplicitPreference(candidate.text, for: reading) {
                customCandidates.append(candidate)
            } else {
                otherCandidates.append(candidate)
            }
        }
        candidates = pinnedCandidates + customCandidates + otherCandidates

        // 5. English raw buffer fallback
        let hasExactCaseInsensitiveSingleEnglish = (candidates.count == 1)
            && (candidates.first?.comment == "英")
            && (candidates.first?.text.lowercased() == rawInput.lowercased())
        if !seenWords.contains(rawInput) && !hasExactCaseInsensitiveSingleEnglish {
            candidates.append(
                Candidate(
                    text: rawInput,
                    comment: "英",
                    consumedInputLength: fullInputCount
                )
            )
        }
        
        return candidates
    }
}
