import Foundation

/// 同じ語の見分け方(設計書「同じ語の揺れは、1つの語にまとめる」)。
/// 大文字と小文字・全角と半角・空白・中黒・ハイフン・点の違いは同じ語とみなす。表記は辞書にある書き方のまま残し、比べるときだけそろえる
public enum DictionaryTerms {
    static let ignored: Set<Character> = [" ", "\u{3000}", "・", "-", "‐", "_", "."]

    /// 比べるための形
    public static func key(_ text: String) -> String {
        // 全角の英数字と記号だけを半角にする(カタカナは半角にしない)
        let width = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            (0xFF01...0xFF5E).contains(scalar.value) ? Unicode.Scalar(scalar.value - 0xFEE0)! : scalar
        }))
        return String(width.lowercased().filter { !ignored.contains($0) })
    }

    /// 置き換え元に足そうとする表記が、すでにある置き換え元で直せるか(足しても効き目が変わらない重複か)。
    /// 見分けの形(`key`)ではなく、置き換えの規則そのもので比べる: vi-test があっても、vi.test は vi-test の規則に当たらないので重複ではない。
    /// 置き換えに使えない表記(漢字・かなを含む)は、同じ字のときだけ重複とする
    public static func isCovered(_ variant: String, by from: [String]) -> Bool {
        let variant = variant.trimmingCharacters(in: .whitespaces)
        guard TermReplacer.kind(of: variant) != .unsupported else { return from.contains(variant) }
        let whole = NSRange(variant.startIndex..., in: variant)
        return from.contains { existing in
            guard let pattern = TermReplacer.pattern(for: existing) else { return false }
            return pattern.firstMatch(in: variant, range: whole)?.range == whole
        }
    }

    /// 同じ語とみなせる辞書の語の位置
    public static func index(of surface: String, in entries: [DictionaryEntry]) -> Int? {
        let wanted = key(surface)
        guard !wanted.isEmpty else { return nil }
        return entries.firstIndex { key($0.surface) == wanted }
    }

    /// 同じ語とみなせるのに、別の語になっている組(辞書の窓の「重なり」)
    public static func sameTermGroups(_ entries: [DictionaryEntry]) -> [[String]] {
        var groups: [String: [String]] = [:]
        var order: [String] = []
        for entry in entries {
            let entryKey = key(entry.surface)
            guard !entryKey.isEmpty else { continue }
            if groups[entryKey] == nil { order.append(entryKey) }
            groups[entryKey, default: []].append(entry.surface)
        }
        return order.compactMap { groups[$0] }.filter { Set($0).count > 1 }
    }

    /// 読みとして持てる形(カタカナ)にする。ひらがなはカタカナに直し、空白と中黒を除く。カタカナにならなければ nil
    public static func reading(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let katakana = (trimmed.applyingTransform(.hiraganaToKatakana, reverse: false) ?? trimmed).filter { $0 != " " && $0 != "・" }
        guard !katakana.isEmpty, katakana.allSatisfy(\.isKatakana) else { return nil }
        return katakana
    }
}

/// 誤りを直して辞書に入れる(直す窓と候補の窓から)。すでに辞書にある語なら新しい語を作らず、その語に足す
public enum DictionaryFix {
    public enum Outcome: Equatable, Sendable {
        /// 新しい語として足した
        case added
        /// すでにある語に、置き換え元か読みを足した
        case extended
        /// すでにある語で、足すものが無かった
        case unchanged
    }

    public struct Result: Equatable, Sendable {
        public let entries: [DictionaryEntry]
        public let outcome: Outcome
        /// 足した先の語の表記(すでにある語なら、辞書にある書き方)
        public let surface: String
    }

    /// - Parameters:
    ///   - heard: 誤って出た字。置き換えに使える字の種類で、`mode` が置き換えなら置き換え元に入れる
    ///   - reading: 読み(任意)。カタカナかひらがなのときだけ読みの欄に入れる
    public static func apply(
        heard: String, surface: String, reading: String = "", mode: InsertionMode,
        source: DictionaryEntry.Source = .manual, to entries: [DictionaryEntry]
    ) -> Result? {
        let surface = surface.trimmingCharacters(in: .whitespaces)
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !surface.isEmpty else { return nil }
        let replaces = mode == .replace && !heard.isEmpty && TermReplacer.kind(of: heard) != .unsupported
            && heard != surface
        let newReading = DictionaryTerms.reading(reading)
        var entries = entries
        if let index = DictionaryTerms.index(of: surface, in: entries) {
            let entry = entries[index]
            var from = entry.from
            var readings = entry.readings
            // 同じ語とみなせる置き換え元がもうあれば足さない(置き換えは大文字と小文字・空白の違いも当てる)
            if replaces, !DictionaryTerms.isCovered(heard, by: from) {
                from.append(heard)
            }
            if let newReading, !entry.hintReadings.contains(newReading) {
                readings.append(newReading)
            }
            guard from != entry.from || readings != entry.readings else {
                return Result(entries: entries, outcome: .unchanged, surface: entry.surface)
            }
            entries[index] = entry.with(from: from, readings: readings)
            return Result(entries: entries, outcome: .extended, surface: entry.surface)
        }
        let readings = newReading.map { reading in replaces && heard == reading ? [] : [reading] } ?? []
        entries.append(DictionaryEntry(surface: surface, from: replaces ? [heard] : [], readings: readings, hint: true, pinned: false, source: source))
        return Result(entries: entries, outcome: .added, surface: surface)
    }
}

/// 直す窓で、正しい表記の欄に出す辞書の語の候補
public enum FixSuggestions {
    public static let limit = 3
    /// 読みが近いとみなす下限
    public static let minimumSimilarity = 0.5

    /// 打った字で始まる語・含む語を先に、続けて出た字に読みが近い語を並べる
    public static func suggest(typed: String, heard: String, entries: [DictionaryEntry], limit: Int = limit) -> [String] {
        var result: [String] = []
        let typedKey = DictionaryTerms.key(typed)
        if !typedKey.isEmpty {
            let keyed = entries.map { (surface: $0.surface, key: DictionaryTerms.key($0.surface)) }
            result += keyed.filter { $0.key.hasPrefix(typedKey) }.map(\.surface)
            result += keyed.filter { !$0.key.hasPrefix(typedKey) && $0.key.contains(typedKey) }.map(\.surface)
        }
        let heardKey = NearDictionary.key(heard)
        if heardKey.count >= 2 {
            let near = entries.map { entry -> (surface: String, similarity: Double) in
                let keys = ([entry.surface] + entry.from + entry.readings).map(NearDictionary.key)
                return (entry.surface, keys.map { NearDictionary.similarity(heardKey, $0) }.max() ?? 0)
            }
            result += near.filter { $0.similarity >= minimumSimilarity }.sorted { $0.similarity > $1.similarity }.map(\.surface)
        }
        var seen: Set<String> = []
        return result.filter { seen.insert($0).inserted }.prefix(limit).map { $0 }
    }
}

/// 同じ語なのに別の語になっている2つを、1つにまとめる(辞書の窓の「この語にまとめる」)
public enum DictionaryMerge {
    /// `source` を `target` にまとめた辞書の語。`source` の表記と置き換え元は `target` の置き換え元に入れ、
    /// 置き換えに使えない字の種類はカタカナなら読みに、それ以外は捨てる。どちらかが見つからなければ nil
    public static func merge(_ source: String, into target: String, entries: [DictionaryEntry]) -> [DictionaryEntry]? {
        guard source != target,
              let sourceIndex = entries.firstIndex(where: { $0.surface == source }),
              let targetIndex = entries.firstIndex(where: { $0.surface == target }) else { return nil }
        let from = entries[sourceIndex]
        let into = entries[targetIndex]
        var variants = into.from
        var readings = into.readings
        for text in [from.surface] + from.from where text != into.surface && !variants.contains(text) {
            if TermReplacer.kind(of: text) != .unsupported {
                variants.append(text)
            } else if let reading = DictionaryTerms.reading(text), !readings.contains(reading) {
                readings.append(reading)
            }
        }
        for reading in from.readings where !readings.contains(reading) {
            readings.append(reading)
        }
        var result = entries
        result[targetIndex] = into.with(from: variants, readings: readings, hint: into.hint || from.hint, pinned: into.pinned || from.pinned)
        result.remove(at: sourceIndex)
        return result
    }
}
