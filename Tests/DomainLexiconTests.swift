import Foundation
import Testing

@testable import AetherKey

@Suite("Built-in Offline Domain Lexicon Tests", .serialized)
struct DomainLexiconTests {
    private func withDefaultDomainSettings(_ body: () throws -> Void) rethrows {
        let settings = AetherSettings.shared
        let savedPlaces = settings.isChinaPlacesLexiconEnabled
        let savedIdioms = settings.isIdiomsLexiconEnabled
        let savedClassical = settings.isClassicalChineseLexiconEnabled
        let savedPoetry = settings.isPoetryLexiconEnabled
        let savedLiterary = settings.isLiteraryPriorityEnabled
        let savedScheme = settings.pinyinScheme

        settings.isChinaPlacesLexiconEnabled = true
        settings.isIdiomsLexiconEnabled = true
        settings.isClassicalChineseLexiconEnabled = true
        settings.isPoetryLexiconEnabled = true
        settings.isLiteraryPriorityEnabled = false
        settings.pinyinScheme = .full
        defer {
            settings.isChinaPlacesLexiconEnabled = savedPlaces
            settings.isIdiomsLexiconEnabled = savedIdioms
            settings.isClassicalChineseLexiconEnabled = savedClassical
            settings.isPoetryLexiconEnabled = savedPoetry
            settings.isLiteraryPriorityEnabled = savedLiterary
            settings.pinyinScheme = savedScheme
        }
        try body()
    }

    @Test("Offline SQLite database loads with full 4-domain metadata")
    func databaseAvailableAndPopulated() {
        let store = DomainLexiconStore.shared
        #expect(store.isAvailable)
        #expect(store.entryCount(for: .chinaPlaces) >= 50_000)
        #expect(store.entryCount(for: .idioms) >= 30_000)
        #expect(store.entryCount(for: .classicalChinese) >= 20_000)
        #expect(store.entryCount(for: .poetry) >= 20_000)
    }

    @Test("China all-region places including polyphones, counties, townships, HK/MO/TW, and landmarks")
    func chinaPlacesCoverageAndPolyphones() {
        withDefaultDomainSettings {
            let engine = PinyinEngine.shared
            let expectedOnPage1: [(String, String)] = [
                ("panyu", "番禺"),
                ("lu'an", "六安"),
                ("bozhou", "亳州"),
                ("hongtong", "洪洞"),
                ("yuxian", "蔚县"),
                ("yueqing", "乐清"),
                ("kangding", "康定"),
                ("anji", "安吉"),
                ("xitang", "西塘"),
                ("mangshi", "芒市"),
                ("jinghong", "景洪"),
                ("hengdianzhen", "横店镇"),
                ("xintangzhen", "新塘镇"),
                ("pudongxinqu", "浦东新区"),
                ("lujiazui", "陆家嘴"),
                ("yuhangqu", "余杭区"),
                ("jiulong", "九龙"),
                ("gaoxiong", "高雄"),
            ]
            for (input, expected) in expectedOnPage1 {
                let candidates = engine.query(rawInput: input).prefix(10).map(\.text)
                #expect(candidates.contains(expected), "Expected \(expected) in top 10 for '\(input)', got \(candidates)")
            }
            // Single-syllable collision check: "luan" should still offer 六安 alongside single chars
            let luanTop = engine.query(rawInput: "luan").prefix(12).map(\.text)
            #expect(luanTop.contains("六安"), "Expected 六安 in collision candidates for 'luan', got \(luanTop)")
        }
    }

    @Test("Chinese idioms, polyphone variants, and 4-letter initial abbreviations")
    func idiomsAndAbbreviations() {
        withDefaultDomainSettings {
            let engine = PinyinEngine.shared
            let exactIdioms: [(String, String)] = [
                ("qieerbushe", "锲而不舍"),
                ("qierbushe", "锲而不舍"),
                ("xuyuweiyi", "虚与委蛇"),
                ("dafupianpian", "大腹便便"),
                ("yipushihan", "一暴十寒"),
                ("tuqiongbixian", "图穷匕见"),
                ("pofuchenzhou", "破釜沉舟"),
                ("weiyuchoumou", "未雨绸缪"),
            ]
            for (input, expected) in exactIdioms {
                let candidates = engine.query(rawInput: input).prefix(5).map(\.text)
                #expect(candidates.contains(expected), "Expected idiom \(expected) for '\(input)', got \(candidates)")
            }

            // 4-char idiom abbreviations
            let yffs = engine.query(rawInput: "yffs").prefix(6).map(\.text)
            #expect(yffs.contains("一帆风顺"), "Expected 一帆风顺 for abbr 'yffs', got \(yffs)")
            let hstz = engine.query(rawInput: "hstz").prefix(6).map(\.text)
            #expect(hstz.contains("画蛇添足"), "Expected 画蛇添足 for abbr 'hstz', got \(hstz)")
        }
    }

    @Test("Classical Chinese quotes, vocabulary, and Literary Priority mode")
    func classicalChineseAndLiteraryMode() {
        withDefaultDomainSettings {
            let engine = PinyinEngine.shared
            let exactClassical: [(String, String)] = [
                ("xueershixizhi", "学而时习之"),
                ("buyiyuehu", "不亦说乎"),
                ("luoxiayuguwuqifei", "落霞与孤鹜齐飞"),
                ("qiushuigongchangtianyise", "秋水共长天一色"),
                ("xiantianxiazhiyoueryou", "先天下之忧而忧"),
                ("houtianxiazhileerle", "后天下之乐而乐"),
                ("haohaoshangshang", "浩浩汤汤"),
                ("haohaotangtang", "浩浩汤汤"),
                ("ruozhihe", "若之何"),
                ("chushibiao", "出师表"),
            ]
            for (input, expected) in exactClassical {
                let candidates = engine.query(rawInput: input).prefix(5).map(\.text)
                #expect(candidates.contains(expected), "Expected classical '\(expected)' for '\(input)', got \(candidates)")
            }

            // Everyday mode: modern word stays #1 for 'shiyi', while '是以' is still reachable
            let modernShiyi = engine.query(rawInput: "shiyi").map(\.text)
            #expect(modernShiyi.first != "是以", "Everyday mode must not displace modern #1 for 'shiyi'")
            #expect(modernShiyi.prefix(12).contains("是以"), "Expected 是以 in top 12 for 'shiyi', got \(modernShiyi.prefix(12))")

            // Literary priority mode: '是以' moves ahead of modern words
            AetherSettings.shared.isLiteraryPriorityEnabled = true
            let literaryShiyi = engine.query(rawInput: "shiyi").prefix(4).map(\.text)
            #expect(literaryShiyi.contains("是以"), "Expected 是以 in top 4 under literary priority, got \(literaryShiyi)")
            #expect(literaryShiyi.first == "是以", "Expected 是以 at #1 under literary priority, got \(literaryShiyi)")
        }
    }

    @Test("Classic poetry verses, ancient/modern dual readings, abbreviations, and next-line continuations")
    func poetryDualReadingsAbbreviationsAndContinuations() {
        withDefaultDomainSettings {
            let engine = PinyinEngine.shared
            let exactVerses: [(String, String)] = [
                ("chuangqianmingyueguang", "床前明月光"),
                ("qianjinsanjinhuanfulai", "千金散尽还复来"),
                ("qiangjinjiu", "将进酒"),
                ("jiangjinjiu", "将进酒"),
                ("yuanshanghanshanshijingxie", "远上寒山石径斜"),
                ("yuanshanghanshanshijingxia", "远上寒山石径斜"),
                ("yijihongchenfeizixiao", "一骑红尘妃子笑"),
                ("yiqihongchenfeizixiao", "一骑红尘妃子笑"),
                ("chunjianghuayueye", "春江花月夜"),
                ("shanchongshuifuyiwulu", "山重水复疑无路"),
                ("liuanhuamingyouyicun", "柳暗花明又一村"),
            ]
            for (input, expected) in exactVerses {
                let candidates = engine.query(rawInput: input).prefix(5).map(\.text)
                #expect(candidates.contains(expected), "Expected poetry '\(expected)' for '\(input)', got \(candidates)")
            }

            // Long verse initial abbreviations
            let cqmyg = engine.query(rawInput: "cqmyg").prefix(5).map(\.text)
            #expect(cqmyg.contains("床前明月光"), "Expected 床前明月光 for abbr 'cqmyg', got \(cqmyg)")
            let cfplhys = engine.query(rawInput: "cfplhys").prefix(5).map(\.text)
            #expect(cfplhys.contains("长风破浪会有时"), "Expected 长风破浪会有时 for abbr 'cfplhys', got \(cfplhys)")

            // Next-line verse continuations (with and without trailing punctuation)
            let cont1 = engine.query(rawInput: "ys", precedingText: "床前明月光，").prefix(3).map(\.text)
            #expect(cont1.contains("疑是地上霜"), "Expected 疑是地上霜 continuation after 床前明月光，, got \(cont1)")

            let cont2 = engine.query(rawInput: "qsg", precedingText: "落霞与孤鹜齐飞").prefix(3).map(\.text)
            #expect(cont2.contains("秋水共长天一色"), "Expected 秋水共长天一色 continuation, got \(cont2)")

            // 7-char verse inside longer composed sentence (span = 7)
            let composed = engine.query(rawInput: "woqukangding").prefix(5).map(\.text)
            #expect(composed.contains("我去康定"), "Expected sentence composition 我去康定, got \(composed)")
        }
    }

    @Test("Double Pinyin (Flypy) automatically inherits offline domain lexicons")
    func doublePinyinIntegration() {
        withDefaultDomainSettings {
            // Flypy: "chuangqianmingyueguang" -> il (chuang) qm (qian) mk (ming) yt (yue) gl (guang)
            let verse = DoublePinyin.query("ilqmmkytgl", scheme: .flypy).prefix(5).map(\.text)
            #expect(verse.contains("床前明月光"), "Expected Flypy 床前明月光, got \(verse)")

            // Flypy: "hengdianzhen" -> hg (heng) dm (dian) vf (zhen)
            let town = DoublePinyin.query("hgdmvf", scheme: .flypy).prefix(5).map(\.text)
            #expect(town.contains("横店镇"), "Expected Flypy 横店镇, got \(town)")
        }
    }

    @Test("Domain toggle isolation and everyday top-1 ranking non-regression")
    func domainTogglesAndEverydayNonRegression() {
        withDefaultDomainSettings {
            let engine = PinyinEngine.shared
            // Everyday #1 protection
            let everydayChecks: [(String, String)] = [
                ("nihao", "你好"),
                ("xianshi", "显示"),
                ("beijing", "北京"),
                ("shiyan", "实验"),
                ("dali", "大力"),
                ("chengdu", "程度"),
                ("yiwu", "义务"),
                ("jintian", "今天"),
            ]
            for (input, expectedTop) in everydayChecks {
                let first = engine.query(rawInput: input).first?.text
                #expect(first == expectedTop, "Everyday #1 regressed for '\(input)': expected \(expectedTop), got \(String(describing: first))")
            }

            // Disabling China places hides exclusive township entries
            AetherSettings.shared.isChinaPlacesLexiconEnabled = false
            let disabledTown = engine.query(rawInput: "hengdianzhen").map(\.text)
            #expect(!disabledTown.contains("横店镇"), "Disabled chinaPlaces should not surface 横店镇")

            // Disabling poetry hides poetry-only verses and continuations
            AetherSettings.shared.isPoetryLexiconEnabled = false
            let disabledPoetry = engine.query(rawInput: "yuanshanghanshanshijingxia").map(\.text)
            #expect(!disabledPoetry.contains("远上寒山石径斜"), "Disabled poetry should not surface 远上寒山石径斜")
            let disabledCont = engine.query(rawInput: "ys", precedingText: "床前明月光，").map(\.text)
            #expect(!disabledCont.contains("疑是地上霜"), "Disabled poetry should not surface poetry continuation")
        }
    }

    @Test("Graceful degradation when database path does not exist")
    func missingDatabaseGracefulFallback() {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nonexistent-\(UUID().uuidString).sqlite")
        let store = DomainLexiconStore(databaseURL: missingURL)
        #expect(!store.isAvailable)
        #expect(store.exactMatches(forPinyin: "panyu", domains: .all).isEmpty)
        #expect(store.abbreviationMatches(forAbbr: "yffs", domains: .all).isEmpty)
        #expect(store.continuationMatches(precedingText: "床前明月光", input: "ys", domains: .all).isEmpty)
        #expect(store.entryCount(for: .chinaPlaces) == 0)
    }

    @Test("Concurrent multi-threaded queries on fresh DomainLexiconStore are deadlock-free")
    func concurrentColdStartStress() async {
        let freshStore = DomainLexiconStore()
        let keys = ["panyu", "qieerbushe", "xueershixizhi", "chuangqianmingyueguang", "hengdianzhen", "luoxiayuguwuqifei"]
        await withTaskGroup(of: Int.self) { group in
            for worker in 0..<12 {
                group.addTask {
                    var hits = 0
                    for round in 0..<25 {
                        let key = keys[(worker + round) % keys.count]
                        if !freshStore.exactMatches(forPinyin: key, domains: .all, limit: 8).isEmpty {
                            hits += 1
                        }
                    }
                    return hits
                }
            }
            var totalHits = 0
            for await count in group {
                totalHits += count
            }
            #expect(totalHits == 12 * 25)
        }
    }
}
