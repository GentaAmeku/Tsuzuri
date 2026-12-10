import Foundation

/// 直す窓で選んだ所。貼り直す直前に、同じ所がまだ選ばれているかを確かめるために残す
public struct SelectionAnchor: Equatable, Sendable {
    /// 選んだアプリ
    public let pid: Int32
    /// 選んだ字
    public let text: String
    /// 選んだ範囲(アクセシビリティで読めたときだけ。⌘C で読んだときは nil)
    public let range: Range<Int>?

    public init(pid: Int32, text: String, range: Range<Int>?) {
        self.pid = pid
        self.text = text
        self.range = range
    }
}

/// 直したあと、選んだ所へ正しい表記を貼り直してよいか(設計書「誤りに気づいたときに直す(段階5)」)。
/// アプリが同じでも、別の欄や別の所を選んでいれば、そこを上書きしてしまう。
/// アクセシビリティで、同じ欄の同じ範囲に同じ字がまだ選ばれていると確かめられたときだけ貼る。確かめられなければ貼らない
public enum PasteBack {
    /// - Parameters:
    ///   - original: 直す窓を出したときに選んでいた所
    ///   - current: 貼る直前に読み直した所。読めなければ nil
    ///   - sameElement: 貼る直前の入力欄が、選んだときと同じ要素か
    public static func canPaste(original: SelectionAnchor, current: SelectionAnchor?, sameElement: Bool) -> Bool {
        guard sameElement, let current, current.pid == original.pid, current.text == original.text,
              let range = original.range else { return false }
        return current.range == range
    }

    /// 貼り直しの副作用(クリップボードに置く・⌘V を送る)の直前に、貼ってよいか。
    /// 選んだ所を確かめたあとでも、安全な入力(パスワード欄など)が有効になっていれば貼らない
    public static func mayPasteNow(secureInput: Bool) -> Bool {
        !secureInput
    }
}

/// 直すキーを押したとき、使うアプリで選んだ字をどう扱うか。
/// 選んだ字はアクセシビリティでだけ読む。⌘C で写して読むと、写した中身がどのアプリのものか確かめられず、
/// 待つ間にほかのアプリがしたコピーを取り込んだり消したりしうるので、クリップボードは読まない
public enum FixStart: Equatable {
    /// パスワード欄などの安全な入力の間。何も読まない
    case secureInput
    /// 選んだ字を読めた。入れたあと、その所へ貼り直せる
    case selection(String)
    /// 読めなかった(選んでいない・アクセシビリティで読めないアプリ・長すぎる)。直す窓で、出た字を打つか直前の文から選んでもらう
    case manualEntry

    public static let maximumSelection = 30

    public static func decide(secureInput: Bool, accessibilityText: String?) -> FixStart {
        if secureInput { return .secureInput }
        guard let text = accessibilityText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.count <= maximumSelection, !text.contains(where: \.isNewline) else { return .manualEntry }
        return .selection(text)
    }

    /// 貼り直す前に選んだ所を読み直してよいか。安全な入力に替わっていたら読まない(貼りもしない)
    public static func mayReadAgain(secureInput: Bool) -> Bool {
        !secureInput
    }
}

/// 辞書のファイルへ書いてよいか。読み込みに失敗している間や、編集を始めたあとに外で直されたときは書かない
/// (前に読めた古い中身で、手で直したファイルを上書きしないため)
public enum DictionarySaveGuard {
    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// ファイルが読めない(書き方の誤りなど)。直して読めるようになるまで書かない
        case unreadable
        /// 編集を始めたあとに、ファイルが別のところで直された
        case changedOnDisk

        public var description: String {
            switch self {
            case .unreadable:
                "辞書のファイルを読めないので、書き込みを止めています。ファイルを直して読めるようにしてから、もう一度直してください"
            case .changedOnDisk:
                "編集を始めたあとに、辞書のファイルが別のところで直されました。読み直してから、もう一度直してください"
            }
        }
    }

    public static func check(loadFailed: Bool, base: Date?, current: Date?) -> Refusal? {
        if loadFailed { return .unreadable }
        if base != current { return .changedOnDisk }
        return nil
    }
}

/// 辞書の語が文に出た所を探す。使われた回数・誤爆の比べ・例のどれにも同じ決まりを使う。
/// 大文字小文字は区別しない(node も Node)。語の端が英数字なら、その外側に英数字が続く所(NodeJS の Node)や、
/// 「.」を挟んで英数字が続く所(Node.js の Node)は数えない。
/// 端がカタカナなら、外側にカタカナや長音が続く所は数えない。長い語から探し、その中の短い語(Claude Code の中の Claude)は数えない
public enum TermMatcher {
    public struct Match: Equatable, Sendable {
        public let surface: String
        /// 字(Character)の位置
        public let range: Range<Int>
    }

    public static func matches(of surfaces: [String], in text: [Character]) -> [Match] {
        let folded = text.map(fold)
        var found: [Match] = []
        for surface in Set(surfaces).sorted(by: { ($0.count, $0) > ($1.count, $1) }) where !surface.isEmpty {
            let pattern = surface.map(fold)
            guard pattern.count <= text.count else { continue }
            var index = 0
            while index + pattern.count <= text.count {
                let range = index..<(index + pattern.count)
                if Array(folded[range]) == pattern,
                   isBoundary(before: index, first: Array(surface).first!, in: text),
                   isBoundary(after: range.upperBound, last: Array(surface).last!, in: text),
                   !found.contains(where: { $0.range.overlaps(range) }) {
                    found.append(Match(surface: surface, range: range))
                    index = range.upperBound
                } else {
                    index += 1
                }
            }
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    public static func matches(of surfaces: [String], in text: String) -> [Match] {
        matches(of: surfaces, in: Array(text))
    }

    /// 語ごとの出た回数
    public static func counts(of surfaces: [String], in text: String) -> [String: Int] {
        matches(of: surfaces, in: text).reduce(into: [:]) { $0[$1.surface, default: 0] += 1 }
    }

    static func fold(_ character: Character) -> String {
        character.isASCII ? character.lowercased() : String(character)
    }

    static func isBoundary(before index: Int, first: Character, in text: [Character]) -> Bool {
        guard index > 0 else { return true }
        let previous = text[index - 1]
        if first.isASCIIAlphanumeric {
            // 「.」を挟んで英数字が続くときは同じ語の途中(置き換えと同じ。next.config の config)
            let dotted = previous == "." && index > 1 && text[index - 2].isASCIIAlphanumeric
            return !previous.isASCIIAlphanumeric && !dotted
        }
        if first.isKatakana || first == "ー" { return !(previous.isKatakana || previous == "ー") }
        return true
    }

    static func isBoundary(after index: Int, last: Character, in text: [Character]) -> Bool {
        guard index < text.count else { return true }
        let next = text[index]
        if last.isASCIIAlphanumeric {
            // Node.js の Node は数えない。文末の「.」は語を続けない
            let dotted = next == "." && index + 1 < text.count && text[index + 1].isASCIIAlphanumeric
            return !next.isASCIIAlphanumeric && !dotted
        }
        if last.isKatakana || last == "ー" { return !(next.isKatakana || next == "ー") }
        return true
    }
}
