import Foundation
import Testing
@testable import TsuzuriCore

private func word(_ surface: String, from: [String] = [], readings: [String] = [], hint: Bool = true, pinned: Bool = false) -> DictionaryEntry {
    DictionaryEntry(surface: surface, from: from, readings: readings, hint: hint, pinned: pinned, source: .manual)
}

@Suite("読みの欄")
struct ReadingFieldTests {
    @Test("読みの欄の無い今までのファイルも読め、読みが無ければ書き出しにも出さない")
    func compatibleFile() throws {
        let json = #"{"version":1,"entries":[{"surface":"Claude Code","from":["クロードコード"],"hint":true,"pinned":false,"source":"manual"}],"fillers":[]}"#
        let file = try JSONDecoder().decode(DictionaryFile.self, from: Data(json.utf8))
        #expect(file.entries[0].readings.isEmpty)
        let written = String(decoding: try JSONEncoder().encode(file), as: UTF8.self)
        #expect(!written.contains("readings"))
    }

    @Test("main の読み「メイン」は Haas-ja に渡すが、置き換えには使わない")
    func readingIsNotReplacement() {
        let main = word("main", readings: ["メイン"])
        #expect(HaasKeywords.text(for: [main]) == "main=メイン")
        let shaper = TextShaper(dictionary: DictionaryFile(version: 1, entries: [main], fillers: []))
        #expect(shaper.shape("メインの画面") == "メインの画面")
    }

    @Test("Haas-ja には、読みとカタカナの置き換え元を重ならないように渡す")
    func keywordsMergeReadings() {
        let entry = word("Vitest", from: ["Bテスト", "ビテスト"], readings: ["ヴィテスト", "ビテスト"])
        #expect(HaasKeywords.text(for: [entry]) == "Vitest=ヴィテスト,ビテスト")
    }
}

@Suite("同じ語の揺れをまとめる")
struct SameTermTests {
    @Test("大文字と小文字・全角・空白・中黒の違いは同じ語とみなす")
    func keys() {
        #expect(DictionaryTerms.key("gemini") == DictionaryTerms.key("Gemini"))
        #expect(DictionaryTerms.key("ＧＥＭＩＮＩ") == DictionaryTerms.key("Gemini"))
        #expect(DictionaryTerms.key("ClaudeCode") == DictionaryTerms.key("Claude Code"))
        #expect(DictionaryTerms.key("クロード・コード") == DictionaryTerms.key("クロードコード"))
        #expect(DictionaryTerms.key("Gemini") != DictionaryTerms.key("Gemma"))
    }

    @Test("jemini・ジェミニ・ジェミナイを直すと、どれも1つの Gemini の置き換え元に入る")
    func variantsGoToOneEntry() throws {
        var entries = [word("Gemini")]
        for heard in ["jemini", "ジェミニ", "ジェミナイ"] {
            let result = try #require(DictionaryFix.apply(heard: heard, surface: "gemini", mode: .replace, to: entries))
            #expect(result.surface == "Gemini")
            entries = result.entries
        }
        #expect(entries.count == 1)
        #expect(entries[0].from == ["jemini", "ジェミニ", "ジェミナイ"])
    }

    @Test("同じ化けた表記を2度直しても、置き換え元は1つ")
    func noDuplicateVariant() throws {
        let entries = [word("Gemini", from: ["ジェミニ"])]
        let result = try #require(DictionaryFix.apply(heard: "ジェミ・ニ", surface: "Gemini", mode: .replace, to: entries))
        #expect(result.outcome == .unchanged)
    }

    @Test("新しい語は、出た字を置き換え元に、打った読みを読みの欄に入れる")
    func newEntry() throws {
        let result = try #require(DictionaryFix.apply(heard: "オルカー", surface: "Orca", reading: "おるか", mode: .replace, to: []))
        #expect(result.outcome == .added)
        #expect(result.entries == [DictionaryEntry(surface: "Orca", from: ["オルカー"], readings: ["オルカ"], hint: true, pinned: false, source: .manual)])
    }

    @Test("漢字の誤りは置き換え元にせず、表記をヒントの語として入れる")
    func kanjiIsHintOnly() throws {
        let result = try #require(DictionaryFix.apply(heard: "性的", surface: "静的", mode: .replace, to: []))
        #expect(result.entries[0].from.isEmpty)
    }

    @Test("候補の窓から入れるときも、表記がすでにある語ならその語に足す")
    func candidateGoesToExistingEntry() throws {
        let entries = try #require(DictionaryInsertion.insert(heard: "ジェミナイ", surface: "gemini", mode: .replace, into: [word("Gemini")]))
        #expect(entries.count == 1)
        #expect(entries[0].from == ["ジェミナイ"])
    }

    @Test("表記を打ち始めたら辞書の語を、何も打たなければ読みが近い語を候補に出す")
    func suggestions() {
        let entries = [word("Gemini"), word("GitHub"), word("Claude Code", from: ["クロードコード"])]
        #expect(FixSuggestions.suggest(typed: "gi", heard: "", entries: entries) == ["GitHub"])
        #expect(FixSuggestions.suggest(typed: "", heard: "クラウドコード", entries: entries).first == "Claude Code")
    }

    @Test("同じ語の2つをまとめると、表記と置き換え元が残す語に入り、使われた回数も足し合わせる")
    func merge() throws {
        let entries = [word("PR", from: ["プルリク"]), word("pull request", from: ["プルリクエスト"], pinned: true)]
        let merged = try #require(DictionaryMerge.merge("pull request", into: "PR", entries: entries))
        #expect(merged == [DictionaryEntry(surface: "PR", from: ["プルリク", "pull request", "プルリクエスト"], hint: true, pinned: true, source: .manual)])
        var kept = TermUsage(daily: ["2026-12-01": 2])
        kept.absorb(TermUsage(daily: ["2026-12-01": 1, "2026-12-02": 4]))
        #expect(kept.daily == ["2026-12-01": 3, "2026-12-02": 4])
    }

    @Test("同じ語が2つあるときと、同じ置き換え元を2つの語が持つときに知らせる")
    func overlaps() {
        let issues = DictionaryEditing.issues([word("Gemini", from: ["ジェミニ"]), word("gemini"), word("Gemma", from: ["ジェミニ"])])
        #expect(issues.contains(.sameTerm(["Gemini", "gemini"])))
        #expect(issues.contains(.sharedFrom(from: "ジェミニ", surfaces: ["Gemini", "Gemma"])))
        #expect(!issues.contains { $0.blocksSaving })
    }
}

@Suite("語ごとの成績")
struct TermStatsTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    @Test("置き換えで直した所は、どの化けた表記から直したかも返す")
    func replacementsAreReported() {
        let shaper = TextShaper(dictionary: DictionaryFile(version: 1, entries: [word("Gemini", from: ["ジェミニ", "jemini"])], fillers: []))
        let shaped = shaper.shapeReporting("ジェミニと jemini と Gemini")
        #expect(shaped.text == "Gemini と Gemini と Gemini")
        #expect(shaped.replacements == [.init(surface: "Gemini", from: "ジェミニ"), .init(surface: "Gemini", from: "jemini")])
    }

    @Test("30日の成績を語の単位で数え、誤爆が2回以上でヒントで直した回数より多ければ疑う")
    func stats() {
        var usage = TermUsage()
        usage.record(.misfire, at: now, calendar: calendar)
        usage.record(.misfire, at: now.addingTimeInterval(-86_400), calendar: calendar)
        usage.record(.hintFixed, at: now, calendar: calendar)
        usage.record(.misfire, at: now.addingTimeInterval(-40 * 86_400), calendar: calendar)
        let stats = usage.stats(now: now, calendar: calendar)
        #expect(stats.effects.misfire == 2)
        #expect(stats.isMisfireSuspect)
    }

    @Test("今までの usage.json も読める")
    func compatibleUsage() throws {
        let json = #"{"daily":{"2026-12-01":2}}"#
        let usage = try JSONDecoder().decode(TermUsage.self, from: Data(json.utf8))
        #expect(usage.effects.isEmpty)
        #expect(usage.daily["2026-12-01"] == 2)
    }

    @Test("例は新しい順に3件まで残す")
    func examples() {
        var usage = TermUsage()
        for example in ["一", "二", "三", "四", "二"] { usage.addExample(example) }
        #expect(usage.examples == ["二", "四", "三"])
    }

    @Test("30日使われていない語はヒントを休む。固定と、追加して14日以内の語は休まない")
    func resting() {
        let old = TermUsage(addedAt: now.addingTimeInterval(-60 * 86_400))
        #expect(HintSelector.isResting(word("GraphQL"), usage: ["GraphQL": old], now: now, calendar: calendar))
        #expect(HintSelector.isResting(word("GraphQL"), usage: [:], now: now, calendar: calendar))
        #expect(!HintSelector.isResting(word("GraphQL", pinned: true), usage: [:], now: now, calendar: calendar))
        #expect(!HintSelector.isResting(word("Orca"), usage: ["Orca": TermUsage(addedAt: now.addingTimeInterval(-3 * 86_400))], now: now, calendar: calendar))
        #expect(!HintSelector.select(entries: [word("GraphQL")], usage: [:], now: now, calendar: calendar).contains("GraphQL"))
    }
}

@Suite("ヒントの誤爆を見つける")
struct HintMisfireTests {
    let entries = [word("GraphQL", from: ["グラフQL"]), word("Gemini", from: ["ジェミニ"])]

    @Test("辞書に無い製品名が GraphQL に寄せられたら、誤爆とみなす")
    func misfire() {
        let findings = HintMisfire.compare(hinted: "GraphQL の設定を見て", plain: "グロックボットの設定を見て", hintedSurfaces: ["GraphQL"], entries: entries)
        #expect(findings.map(\.verdict) == [.misfire(plain: "グロックボット")])
        #expect(findings[0].after == "の設定を見て")
    }

    @Test("ヒントなしでは読みの近い別の字だったら、ヒントで直したとみなす")
    func fixed() {
        let findings = HintMisfire.compare(hinted: "Gemini に聞いて", plain: "ジェミナイに聞いて", hintedSurfaces: ["Gemini"], entries: entries)
        #expect(findings.map(\.verdict) == [.fixed(plain: "ジェミナイ")])
    }

    @Test("ヒントなしでも同じ語なら、効いていないとみなす")
    func notNeeded() {
        let findings = HintMisfire.compare(hinted: "Gemini に聞いて", plain: "gemini に聞いて", hintedSurfaces: ["Gemini"], entries: entries)
        #expect(findings.map(\.verdict) == [.notNeeded])
    }

    @Test("辞書の語が出ていなければ比べない")
    func appears() {
        #expect(!HintMisfire.appears(["Gemini"], in: "今日の予定"))
        #expect(HintMisfire.appears(["Gemini"], in: "Gemini で"))
        #expect(!HintMisfire.appears(["Gemini"], in: "Geminis で"))
    }
}
