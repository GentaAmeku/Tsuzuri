import Foundation
import Testing
@testable import TsuzuriCore

private func word(_ surface: String, from: [String] = [], readings: [String] = []) -> DictionaryEntry {
    DictionaryEntry(surface: surface, from: from, readings: readings, hint: true, pinned: false, source: .manual)
}

@Suite("直したあとの貼り直し")
struct PasteBackTests {
    let original = SelectionAnchor(pid: 42, text: "ジェミーニ", range: 10..<15)

    @Test("同じ欄の同じ範囲がまだ選ばれていれば貼る")
    func sameSelection() {
        let current = SelectionAnchor(pid: 42, text: "ジェミーニ", range: 10..<15)
        #expect(PasteBack.canPaste(original: original, current: current, sameElement: true))
    }

    @Test("同じアプリでも、別の欄に移っていれば貼らない")
    func otherField() {
        let current = SelectionAnchor(pid: 42, text: "ジェミーニ", range: 10..<15)
        #expect(!PasteBack.canPaste(original: original, current: current, sameElement: false))
    }

    @Test("同じ欄でも、選んだ範囲や字が変わっていれば貼らない")
    func otherSelection() {
        #expect(!PasteBack.canPaste(original: original, current: SelectionAnchor(pid: 42, text: "ジェミーニ", range: 30..<35), sameElement: true))
        #expect(!PasteBack.canPaste(original: original, current: SelectionAnchor(pid: 42, text: "Gemini", range: 10..<16), sameElement: true))
        #expect(!PasteBack.canPaste(original: original, current: SelectionAnchor(pid: 42, text: "", range: 10..<10), sameElement: true))
    }

    @Test("別のアプリ・読み直せないときは貼らない")
    func otherAppOrUnreadable() {
        #expect(!PasteBack.canPaste(original: original, current: SelectionAnchor(pid: 7, text: "ジェミーニ", range: 10..<15), sameElement: true))
        #expect(!PasteBack.canPaste(original: original, current: nil, sameElement: false))
    }

    @Test("選んだときに範囲が読めなかった欄は、確かめられないので貼らない")
    func noRange() {
        let noRange = SelectionAnchor(pid: 42, text: "ジェミーニ", range: nil)
        #expect(!PasteBack.canPaste(original: noRange, current: noRange, sameElement: true))
    }

    @Test("同じアプリの別の欄で同じ字が選ばれていても、欄と範囲を確かめられなければ貼らない")
    func sameTextElsewhereInSameApp() {
        // ⌘C で読んだときのように範囲も欄も分からない所は、同じ字が選ばれていても貼らない
        let unproven = SelectionAnchor(pid: 42, text: "ジェミーニ", range: nil)
        #expect(!PasteBack.canPaste(original: unproven, current: unproven, sameElement: false))
        #expect(!PasteBack.canPaste(original: unproven, current: unproven, sameElement: true))
        // 別の欄の、たまたま同じ範囲
        #expect(!PasteBack.canPaste(original: original, current: original, sameElement: false))
    }

    @Test("選んだ所を確かめたあとでも、⌘V を送る直前に安全な入力が有効なら貼らない")
    func secureInputJustBeforePaste() {
        // 読み直しでは同じ所と確かめられた
        #expect(PasteBack.canPaste(original: original, current: original, sameElement: true))
        // その後の確かめで安全な入力に替わっていたら、貼らない
        #expect(!PasteBack.mayPasteNow(secureInput: true))
        #expect(PasteBack.mayPasteNow(secureInput: false))
    }
}

@Suite("直すキーを押したときの選んだ字の扱い")
struct FixStartTests {
    @Test("アクセシビリティで読めた字は、そのまま選んだ字として使う")
    func readable() {
        #expect(FixStart.decide(secureInput: false, accessibilityText: " ジェミーニ ") == .selection("ジェミーニ"))
    }

    @Test("アクセシビリティで読めないアプリでは、クリップボードを読まず、手で打ってもらう")
    func unreadableFallsBackToManualEntry() {
        // ⌘C に応えないアプリの間に別のアプリがコピーしても、その中身を取り込まない
        #expect(FixStart.decide(secureInput: false, accessibilityText: nil) == .manualEntry)
        #expect(FixStart.decide(secureInput: false, accessibilityText: "") == .manualEntry)
    }

    @Test("長すぎる字や行をまたぐ字は、文を選んだとみなして手で打ってもらう")
    func tooLongOrMultiline() {
        #expect(FixStart.decide(secureInput: false, accessibilityText: String(repeating: "あ", count: 31)) == .manualEntry)
        #expect(FixStart.decide(secureInput: false, accessibilityText: "一行目\n二行目") == .manualEntry)
        #expect(FixStart.decide(secureInput: false, accessibilityText: String(repeating: "あ", count: 30)) == .selection(String(repeating: "あ", count: 30)))
    }

    @Test("安全な入力の間は、読めた字があっても使わない")
    func secureInput() {
        #expect(FixStart.decide(secureInput: true, accessibilityText: "ジェミーニ") == .secureInput)
        #expect(FixStart.decide(secureInput: true, accessibilityText: nil) == .secureInput)
    }

    @Test("貼り直す前の読み直しも、安全な入力の間はしない")
    func readAgain() {
        #expect(FixStart.mayReadAgain(secureInput: false))
        #expect(!FixStart.mayReadAgain(secureInput: true))
    }
}

@Suite("辞書のファイルへ書いてよいか")
struct DictionarySaveGuardTests {
    let date = Date(timeIntervalSince1970: 1_000_000)

    @Test("外で直したファイルが読めない間は、前に読めた中身で上書きしない")
    func refuseWhileUnreadable() {
        // 読めなかったファイルの更新日時を基にしても、書かない
        #expect(DictionarySaveGuard.check(loadFailed: true, base: date, current: date) == .unreadable)
    }

    @Test("編集を始めたあとに直されたら書かない。変わっていなければ書く")
    func changedOnDisk() {
        #expect(DictionarySaveGuard.check(loadFailed: false, base: date, current: date.addingTimeInterval(1)) == .changedOnDisk)
        #expect(DictionarySaveGuard.check(loadFailed: false, base: date, current: date) == nil)
    }
}

@Suite("置き換え元の重複は、置き換えの規則で見る")
struct VariantCoverageTests {
    @Test("vi-test があっても、それでは直らない vi.test は重複にしない")
    func dotIsNotHyphen() {
        #expect(!DictionaryTerms.isCovered("vi.test", by: ["vi-test"]))
        let result = DictionaryFix.apply(heard: "vi.test", surface: "Vitest", mode: .replace, to: [word("Vitest", from: ["vi-test"])])
        #expect(result?.outcome == .extended)
        #expect(result?.entries.first?.from == ["vi-test", "vi.test"])
        // 足した vi.test は、本当に vi.test を直す
        #expect(TermReplacer(entries: result!.entries).replace("vi.test を流す") == "Vitest を流す")
    }

    @Test("今の置き換え元で直る揺れ(大文字小文字・空白・中黒)は重複として足さない")
    func coveredVariants() {
        #expect(DictionaryTerms.isCovered("GEMINI", by: ["jemini", "gemini"]))
        #expect(DictionaryTerms.isCovered("claudecode", by: ["Claude Code"]))
        #expect(DictionaryTerms.isCovered("クロード・コード", by: ["クロードコード"]))
        let result = DictionaryFix.apply(heard: "JEMINI", surface: "Gemini", mode: .replace, to: [word("Gemini", from: ["jemini"])])
        #expect(result?.outcome == .unchanged)
    }

    @Test("置き換えに使えない表記は、同じ字のときだけ重複")
    func unsupportedVariant() {
        #expect(DictionaryTerms.isCovered("性的", by: ["性的"]))
        #expect(!DictionaryTerms.isCovered("製的", by: ["性的"]))
    }
}

@Suite("誤爆の判定は語の中の一致と曖昧さを見る")
struct MisfireAmbiguityTests {
    let entries = [word("Gemini", from: ["jemini"])]

    @Test("ヒントなしで語の前に別の語が付いただけ(ソフトウェアプログラムGemini)は誤爆にしない")
    func surfaceInsideSpan() {
        let findings = HintMisfire.compare(hinted: "これは Gemini です", plain: "これはソフトウェアプログラムGeminiです", hintedSurfaces: ["Gemini"], entries: entries)
        #expect(findings.map(\.verdict) == [.notNeeded])
    }

    @Test("どこが対応するか曖昧な所(長すぎる・漢字やかなが挟まる)は判定しない")
    func ambiguousSpan() {
        #expect(HintMisfire.verdict(surface: "Gemini", plain: Array("ソフトウェアプログラムツール"), entries: entries) == nil)
        #expect(HintMisfire.verdict(surface: "Gemini", plain: Array("グロック用ボット"), entries: entries) == nil)
    }

    @Test("1つの語と言える所で読みが遠ければ、今までどおり誤爆にする")
    func clearMisfire() {
        let entries = [word("GraphQL", from: ["グラフQL"])]
        let findings = HintMisfire.compare(hinted: "GraphQL の設定を見て", plain: "グロックボットの設定を見て", hintedSurfaces: ["GraphQL"], entries: entries)
        #expect(findings.map(\.verdict) == [.misfire(plain: "グロックボット")])
    }
}

@Suite("辞書の語が出た所の見つけ方")
struct TermMatcherTests {
    @Test("大文字小文字は区別しない(node も Node に数える)")
    func caseInsensitive() {
        #expect(HintSelector.occurrences(of: ["Node"], in: "node で動かす") == ["Node": 1])
    }

    @Test("英字の語は、外側に英数字が続く所(NodeJS の Node)を数えない")
    func latinBoundary() {
        #expect(HintSelector.occurrences(of: ["Node"], in: "NodeJS で動かす").isEmpty)
        #expect(HintSelector.occurrences(of: ["Node"], in: "Node.js と Node").count == 1)
    }

    @Test("カタカナの語は、外側にカタカナが続く所を数えない")
    func katakanaBoundary() {
        #expect(HintSelector.occurrences(of: ["メイン"], in: "メインテナンス").isEmpty)
        #expect(HintSelector.occurrences(of: ["メイン"], in: "メインに入れる") == ["メイン": 1])
    }

    @Test("長い語の中の短い語(Claude Code の中の Claude)は数えない")
    func longestFirst() {
        #expect(HintSelector.occurrences(of: ["Claude", "Claude Code"], in: "claude code と Claude") == ["Claude Code": 1, "Claude": 1])
    }

    @Test("誤爆を比べるかどうかも同じ決まりで見る")
    func misfireUsesSameRule() {
        #expect(HintMisfire.appears(["Node"], in: "node で"))
        #expect(!HintMisfire.appears(["Node"], in: "NodeJS で"))
    }
}
