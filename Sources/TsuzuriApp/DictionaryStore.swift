import AppKit
import Observation
import TsuzuriCore

/// 辞書(`dictionary.json`)と使われた回数(`usage.json`)。辞書は本人が手で直すので、
/// 使う直前に更新日時を見て読み直す。壊れていたら、最後に読めた中身を使い続けて知らせる
@Observable
final class DictionaryStore {
    private(set) var dictionary = DictionaryFile(version: 1, entries: [], fillers: [])
    /// 読めなかったときの理由
    private(set) var loadError: String?

    @ObservationIgnored let dictionaryURL: URL
    @ObservationIgnored private let usageURL: URL
    /// 語ごとの使われ方。辞書の窓が成績を出すので、変わったら窓にも知らせる
    private(set) var usage: [String: TermUsage] = [:]
    @ObservationIgnored private var loadedModificationDate: Date?

    init(directory: URL) {
        dictionaryURL = directory.appending(path: "dictionary.json")
        usageURL = directory.appending(path: "usage.json")
        let seeded = seedIfNeeded()
        reloadIfChanged()
        if let data = try? Data(contentsOf: usageURL), let file = try? Self.decoder.decode(UsageFile.self, from: data) {
            usage = file.terms
        }
        if seeded {
            // 最初の辞書の語は、その日に足した語として扱う(14日間はヒントに入る)
            let now = Date()
            for entry in dictionary.entries where usage[entry.surface]?.addedAt == nil {
                usage[entry.surface, default: TermUsage()].addedAt = now
            }
            writeUsage()
        }
    }

    /// 初めて起動したときは、アプリに同梱した最初の辞書(評価用の辞書と同じ語)を置く。置いたら true
    private func seedIfNeeded() -> Bool {
        guard !FileManager.default.fileExists(atPath: dictionaryURL.path),
              let starter = Bundle.main.url(forResource: "starter-dictionary", withExtension: "json") else { return false }
        return (try? FileManager.default.copyItem(at: starter, to: dictionaryURL)) != nil
    }

    /// ファイルの更新日時
    var modificationDate: Date? {
        (try? dictionaryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// 更新日時が変わっていたら読み直す
    func reloadIfChanged() {
        let modified = modificationDate
        guard modified != loadedModificationDate else { return }
        loadedModificationDate = modified
        do {
            dictionary = try JSONDecoder().decode(DictionaryFile.self, from: Data(contentsOf: dictionaryURL))
            loadError = nil
        } catch {
            loadError = "辞書のファイルを読めません(\(error.localizedDescription))。直すまで、前に読めた中身を使います"
        }
    }

    /// 認識に渡す語(上限まで。Mac 内の認識は、さらに上位40語に絞る)
    func hintTerms(now: Date = Date()) -> [String] {
        HintSelector.select(entries: dictionary.entries, usage: usage, now: now)
    }

    /// 語のヒントに渡す語を、上位から順に辞書の語のまま返す(Haas-ja には読みも渡すため)
    func hintEntries(now: Date = Date()) -> [DictionaryEntry] {
        hintTerms(now: now).compactMap { term in dictionary.entries.first { $0.surface == term } }
    }

    /// 辞書に足した日時(足した順に並べるため)。最初の辞書の語には無い
    func addedAt(_ surface: String) -> Date? {
        usage[surface]?.addedAt
    }

    func shaper(waObunSpacing: Bool) -> TextShaper {
        TextShaper(dictionary: dictionary, waObunSpacing: waObunSpacing)
    }

    /// ヒントを休んでいる語か(30日使われていない語)
    func isResting(_ entry: DictionaryEntry, now: Date = Date()) -> Bool {
        HintSelector.isResting(entry, usage: usage, now: now)
    }

    /// 語の30日間の成績
    func stats(for surface: String, now: Date = Date()) -> TermStats {
        (usage[surface] ?? TermUsage()).stats(now: now)
    }

    /// 貼った文を数える。出た辞書の語を使われた回数に、置き換えで直した所を効き目と化けた表記の回数に足す。
    /// 誤爆とみなした語は、その文では使われた回数に数えない(誤爆した語が回数を稼いでヒントに居座らないため)
    func recordDelivery(_ shaped: String, replacements: [TermReplacer.Replacement], findings: [HintMisfire.Finding] = [], at date: Date = Date()) {
        var counts = HintSelector.occurrences(of: dictionary.entries.map(\.surface), in: shaped)
        for finding in findings {
            switch finding.verdict {
            case .misfire:
                counts[finding.surface] = max(0, (counts[finding.surface] ?? 0) - 1)
                usage[finding.surface, default: TermUsage()].record(.misfire, at: date)
            case .fixed:
                usage[finding.surface, default: TermUsage()].record(.hintFixed, at: date)
            case .notNeeded:
                break
            }
        }
        for (surface, count) in counts where count > 0 {
            usage[surface, default: TermUsage()].record(count, at: date)
            if let example = Self.example(of: surface, in: shaped) {
                usage[surface]?.addExample(example)
            }
        }
        for replacement in replacements {
            usage[replacement.surface, default: TermUsage()].record(.replaced, at: date)
            usage[replacement.surface]?.recordVariant(replacement.from, at: date)
        }
        guard !counts.isEmpty || !replacements.isEmpty || !findings.isEmpty else { return }
        writeUsage()
    }

    /// 例: 語の前後20字(候補と同じ長さ。文の全体は残さない)
    /// 語の見つけ方は使われた回数と同じ(`TermMatcher`)。【】の中は文に出たままの字
    static func example(of surface: String, in text: String) -> String? {
        let characters = Array(text)
        guard let range = TermMatcher.matches(of: [surface], in: characters).first?.range else { return nil }
        let before = String(characters[max(0, range.lowerBound - CandidateFilter.contextLength)..<range.lowerBound])
        let after = String(characters[range.upperBound..<min(characters.count, range.upperBound + CandidateFilter.contextLength)])
        return "…\(before)【\(String(characters[range]))】\(after)…"
    }

    /// 直す窓から辞書に入れる。辞書のファイルは書く直前に読み直し、すでにある語ならその語に足す
    @discardableResult
    func applyFix(heard: String, surface: String, reading: String, mode: InsertionMode, context: String?) throws -> DictionaryFix.Result? {
        reloadIfChanged()
        guard let result = DictionaryFix.apply(heard: heard, surface: surface, reading: reading, mode: mode, to: dictionary.entries) else { return nil }
        if result.outcome != .unchanged {
            try save(entries: result.entries, fillers: dictionary.fillers, base: modificationDate)
        }
        let now = Date()
        usage[result.surface, default: TermUsage()].record(.userFixed, at: now)
        if let context, let example = Self.example(of: heard, in: context) {
            usage[result.surface]?.addExample(example.replacingOccurrences(of: "【\(heard)】", with: "【\(heard) → \(result.surface)】"))
        }
        writeUsage()
        return result
    }

    /// 辞書の窓での1つの直しを、その場で保存する。ファイルは書く直前に読み直し、手で直した中身の上に当てる
    func edit(_ change: ([DictionaryEntry]) -> [DictionaryEntry]?, fillers: [String]? = nil) throws {
        reloadIfChanged()
        let next = change(dictionary.entries) ?? dictionary.entries
        guard next != dictionary.entries || (fillers != nil && fillers != dictionary.fillers) else { return }
        try save(entries: next, fillers: fillers ?? dictionary.fillers, base: modificationDate)
    }

    /// 表記を直す。使われた回数は新しい表記に移す
    func rename(_ surface: String, to newSurface: String) throws {
        let newSurface = newSurface.trimmingCharacters(in: .whitespaces)
        guard !newSurface.isEmpty, newSurface != surface else { return }
        try edit { entries in
            guard !entries.contains(where: { $0.surface == newSurface }) else { return nil }
            return entries.map { $0.surface == surface ? $0.with(surface: newSurface) : $0 }
        }
        if let moved = usage.removeValue(forKey: surface) {
            usage[newSurface, default: TermUsage()].absorb(moved)
            writeUsage()
        }
    }

    /// 同じ語の2つを1つにまとめる。使われた回数も足し合わせる
    func merge(_ source: String, into target: String) throws {
        reloadIfChanged()
        guard let entries = DictionaryMerge.merge(source, into: target, entries: dictionary.entries) else { return }
        try save(entries: entries, fillers: dictionary.fillers, base: modificationDate)
        if let moved = usage.removeValue(forKey: source) {
            usage[target, default: TermUsage()].absorb(moved)
        }
        writeUsage()
    }

    /// 編集画面の中身で、辞書のファイルを丸ごと書き換える。書く直前に更新日時を見て、
    /// 編集を始めた時点(`base`)から変わっていたら書かない(手で直した中身を消さないため)。
    /// ファイルが読めない間も書かない(前に読めた古い中身で、手で直しかけたファイルを上書きしないため)
    func save(entries: [DictionaryEntry], fillers: [String], base: Date?) throws {
        if let refusal = DictionarySaveGuard.check(loadFailed: loadError != nil, base: base, current: modificationDate) {
            throw refusal
        }
        let file = DictionaryFile(version: dictionary.version, entries: entries, fillers: fillers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: dictionaryURL, options: .atomic)
        // 足したばかりの語を先にヒントへ入れるため、足した日時を残す
        let before = Set(dictionary.entries.map(\.surface))
        let now = Date()
        for entry in entries where !before.contains(entry.surface) {
            usage[entry.surface, default: TermUsage()].addedAt = now
        }
        writeUsage()
        dictionary = file
        loadedModificationDate = modificationDate
        loadError = nil
    }

    private func writeUsage() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(UsageFile(version: 1, terms: usage)).write(to: usageURL, options: .atomic)
        } catch {
            NSLog("Tsuzuri: 使われた回数を書けません: \(error)")
        }
    }

    func openInEditor() {
        NSWorkspace.shared.open(dictionaryURL)
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// `usage.json` の形
struct UsageFile: Codable {
    var version: Int
    var terms: [String: TermUsage]
}
