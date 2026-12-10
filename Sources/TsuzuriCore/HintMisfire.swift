import Foundation

/// ヒントの誤爆を見つける(設計書「ヒントの誤爆を見つける(Haas-ja のとき)」)。
/// 同じ録音をヒントあり・なしで認識した2つの文を比べ、ヒントとして渡した辞書の語が出た所が、ヒントなしでは何だったかを調べる。
/// ヒントなしでも同じ語なら効いていない、別の字で読みが近ければヒントで直した、カタカナの語で読みが遠ければ誤爆とみなす
public enum HintMisfire {
    /// 誤爆とみなす読みの近さの上限(これ未満なら誤爆)
    public static let maximumSimilarity = 0.5
    public static let minimumLength = 3
    public static let maximumLength = 30

    public enum Verdict: Equatable, Sendable {
        /// ヒントなしでも同じ語だった
        case notNeeded
        /// ヒントなしでは別の字だった(ヒントで直した)
        case fixed(plain: String)
        /// 辞書に無い語が、辞書の語に寄せられたらしい
        case misfire(plain: String)
    }

    public struct Finding: Equatable, Sendable {
        public let surface: String
        public let verdict: Verdict
        /// ヒントなしの文での前後20字(誤爆を候補に出すとき)
        public let before: String
        public let after: String
    }

    /// ヒントありの文に、ヒントとして渡した辞書の語が出ているか(比べるかどうかを決める)
    public static func appears(_ surfaces: [String], in hinted: String) -> Bool {
        !occurrences(of: surfaces, in: Array(hinted)).isEmpty
    }

    public static func compare(hinted: String, plain: String, hintedSurfaces: [String], entries: [DictionaryEntry]) -> [Finding] {
        let left = Array(hinted), right = Array(plain)
        let found = occurrences(of: hintedSurfaces, in: left)
        guard !found.isEmpty else { return [] }
        let pairs = alignment(left, right)
        var findings: [Finding] = []
        for (surface, range) in found {
            let previous = pairs.last { $0.0 < range.lowerBound }?.1 ?? -1
            let next = pairs.first { $0.0 >= range.upperBound }?.1 ?? right.count
            guard previous < next else { continue }
            var start = previous + 1, end = next
            while start < end, !isWordCharacter(right[start]) { start += 1 }
            while end > start, !isWordCharacter(right[end - 1]) { end -= 1 }
            let word = String(right[start..<end])
            let before = String(right[max(0, start - CandidateFilter.contextLength)..<start])
            let after = String(right[end..<min(right.count, end + CandidateFilter.contextLength)])
            guard let verdict = verdict(surface: surface, plain: word, entries: entries) else { continue }
            findings.append(Finding(surface: surface, verdict: verdict, before: before, after: after))
        }
        return findings
    }

    static func verdict(surface: String, plain: String, entries: [DictionaryEntry]) -> Verdict? {
        guard !plain.isEmpty, plain.count <= maximumLength else { return nil }
        if DictionaryTerms.key(plain) == DictionaryTerms.key(surface) { return .notNeeded }
        let entry = entries.first { $0.surface == surface }
        let keys = ([surface] + (entry?.from ?? []) + (entry?.readings ?? [])).map(NearDictionary.key)
        let plainKey = NearDictionary.key(plain)
        let similarity = keys.map { NearDictionary.similarity(plainKey, $0) }.max() ?? 0
        // 漢字・かなの語と英字だけの語は誤爆とみなさない(ヒントなしの認識は英語の語を崩れた英字で出しやすく、正しく出た語まで疑うため)
        let kind = TermReplacer.kind(of: plain)
        let shaped = (kind == .katakana || kind == .mixed) && (minimumLength...maximumLength).contains(plain.count)
        if shaped, similarity < maximumSimilarity { return .misfire(plain: plain) }
        return .fixed(plain: plain)
    }

    static func isWordCharacter(_ character: Character) -> Bool {
        character.isKatakana || character.isASCIIAlphanumeric || character == "ー"
    }

    /// 辞書の語が出た所。長い語から探し、短い語がその中に入るとき(Claude Code の中の Claude)は数えない。
    /// 英字で始まる・終わる語は、その外側に英数字が続かない所だけ
    static func occurrences(of surfaces: [String], in text: [Character]) -> [(String, Range<Int>)] {
        var found: [(String, Range<Int>)] = []
        for surface in Set(surfaces).sorted(by: { $0.count > $1.count }) where !surface.isEmpty {
            let pattern = Array(surface)
            guard pattern.count <= text.count else { continue }
            var index = 0
            while index + pattern.count <= text.count {
                let range = index..<(index + pattern.count)
                if Array(text[range]) == pattern,
                   !(pattern.first!.isASCIIAlphanumeric && index > 0 && text[index - 1].isASCIIAlphanumeric),
                   !(pattern.last!.isASCIIAlphanumeric && range.upperBound < text.count && text[range.upperBound].isASCIIAlphanumeric),
                   !found.contains(where: { $0.1.overlaps(range) }) {
                    found.append((surface, range))
                    index = range.upperBound
                } else {
                    index += 1
                }
            }
        }
        return found.sorted { $0.1.lowerBound < $1.1.lowerBound }
    }

    /// 2つの文の、一致した字の位置の組(最長共通部分列)
    static func alignment(_ left: [Character], _ right: [Character]) -> [(Int, Int)] {
        let n = left.count, m = right.count
        guard n > 0, m > 0 else { return [] }
        var table = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = left[i] == right[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n, j < m {
            if left[i] == right[j] {
                pairs.append((i, j))
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }
}
