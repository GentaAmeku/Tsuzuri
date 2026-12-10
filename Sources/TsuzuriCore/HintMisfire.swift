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
        !TermMatcher.matches(of: surfaces, in: hinted).isEmpty
    }

    public static func compare(hinted: String, plain: String, hintedSurfaces: [String], entries: [DictionaryEntry]) -> [Finding] {
        let left = Array(hinted), right = Array(plain)
        let found = TermMatcher.matches(of: hintedSurfaces, in: left)
        guard !found.isEmpty else { return [] }
        let pairs = alignment(left, right)
        var findings: [Finding] = []
        for match in found {
            let surface = match.surface, range = match.range
            let previous = pairs.last { $0.0 < range.lowerBound }?.1 ?? -1
            let next = pairs.first { $0.0 >= range.upperBound }?.1 ?? right.count
            guard previous < next else { continue }
            var start = previous + 1, end = next
            while start < end, !isWordCharacter(right[start]) { start += 1 }
            while end > start, !isWordCharacter(right[end - 1]) { end -= 1 }
            let span = Array(right[start..<end])
            let before = String(right[max(0, start - CandidateFilter.contextLength)..<start])
            let after = String(right[end..<min(right.count, end + CandidateFilter.contextLength)])
            // 語の中の一致: ヒントなしの文でも、その所に同じ語が出ていれば効いていない
            // (前後に語が足されただけ。Gemini と「ソフトウェアプログラムGemini」)
            if !TermMatcher.matches(of: [surface], in: span).isEmpty {
                findings.append(Finding(surface: surface, verdict: .notNeeded, before: before, after: after))
                continue
            }
            guard let verdict = verdict(surface: surface, plain: span, entries: entries) else { continue }
            findings.append(Finding(surface: surface, verdict: verdict, before: before, after: after))
        }
        return findings
    }

    /// ヒントなしの所が、1つの語と言えるか。語の途中に漢字・かなや記号が挟まる所、
    /// 辞書の語の2倍より長い所は、どこが対応するか曖昧なので判定しない(使われた回数も減らさない)
    static func isClearWord(_ span: [Character], surface: String) -> Bool {
        guard span.allSatisfy({ isWordCharacter($0) || $0 == " " || $0 == "・" }) else { return false }
        return span.count <= 2 * max(surface.count, minimumLength)
    }

    static func verdict(surface: String, plain span: [Character], entries: [DictionaryEntry]) -> Verdict? {
        let plain = String(span)
        guard !plain.isEmpty, plain.count <= maximumLength, isClearWord(span, surface: surface) else { return nil }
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
