import Foundation
import Testing
@testable import TsuzuriCore

private func entry(_ surface: String, from: [String] = []) -> DictionaryEntry {
    DictionaryEntry(surface: surface, from: from, hint: true, pinned: false, source: .manual)
}

@Suite("Haas-ja に渡す語のヒント")
struct HaasKeywordsTests {
    @Test("1語1行で、置き換え元のカタカナを読みにする")
    func readings() {
        let text = HaasKeywords.text(for: [
            entry("Claude Code", from: ["クロードコード", "クラウドコード"]),
            entry("Slack", from: ["スラック"])
        ])
        #expect(text == "Claude Code=クロードコード,クラウドコード\nSlack=スラック")
    }

    @Test("読みの無い語は表記だけを渡す")
    func noReading() {
        #expect(HaasKeywords.text(for: [entry("静的")]) == "静的")
    }

    @Test("英字や混ざった置き換え元は、読みに使わない")
    func onlyKatakanaReadings() {
        #expect(HaasKeywords.text(for: [entry("Claude Code", from: ["cloud code", "クロードコード"])]) == "Claude Code=クロードコード")
        #expect(HaasKeywords.text(for: [entry("Vitest", from: ["Bテスト"])]) == "Vitest")
    }

    @Test("中黒や空白は読みから除き、同じ読みは1つにする")
    func readingSeparators() {
        #expect(HaasKeywords.text(for: [entry("Claude Code", from: ["クロード・コード", "クロードコード"])]) == "Claude Code=クロードコード")
    }

    @Test("区切りの字を含む語は渡さない")
    func unsafeSurface() {
        #expect(HaasKeywords.text(for: [entry("a=b"), entry("改\n行"), entry(""), entry("Slack")]) == "Slack")
    }
}

@Suite("speech worker とのやり取り")
struct SpeechWorkerProtocolTests {
    private func object(_ line: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    @Test("音声は16ビットのリトルエンディアンの base64 にする")
    func chunk() throws {
        let line = SpeechWorkerProtocol.chunkLine(id: "r", seq: 2, samples: [0, 0.5, -1, 2][...])
        #expect(line.last == 0x0A)
        let fields = try object(line)
        #expect(fields["type"] as? String == "chunk")
        #expect(fields["id"] as? String == "r")
        #expect(fields["seq"] as? Int == 2)
        let pcm = try #require(fields["pcm"] as? String)
        let bytes = try #require(Data(base64Encoded: pcm))
        // 0 / 16384 / -32768 / 範囲を超えた分は 32767
        #expect([UInt8](bytes) == [0x00, 0x00, 0x00, 0x40, 0x00, 0x80, 0xFF, 0x7F])
    }

    @Test("語のヒントは改行を含めて1行に収め、空なら送らない")
    func transcribe() throws {
        let line = SpeechWorkerProtocol.transcribeLine(id: "r", sampleRate: 16000, keywords: "Slack=スラック\n静的")
        #expect(line.filter { $0 == 0x0A }.count == 1)
        let fields = try object(line)
        #expect(fields["keywords"] as? String == "Slack=スラック\n静的")
        #expect(fields["sample_rate"] as? Int == 16000)
        let empty = try object(SpeechWorkerProtocol.transcribeLine(id: "r", sampleRate: 16000, keywords: ""))
        #expect(empty["keywords"] == nil)
    }

    @Test("worker の答えを読む", arguments: [
        (#"{"type":"ready","protocol":4,"version":"0.10.1","defaults":{},"model":{"task":"recognition"}}"#, SpeechWorkerProtocol.Message.ready(protocolVersion: 4)),
        (#"{"type":"fatal","error":{"code":"model_file","option":null,"message":"読めません"}}"#, .fatal(code: "model_file", "読めません")),
        (#"{"type":"end","id":"3","text":"差分を確認します。","stop":"complete"}"#, .end(id: "3", text: "差分を確認します。")),
        (#"{"type":"error","id":"3","error":{"code":"invalid_argument","option":"keywords","message":"だめ"}}"#, .error(id: "3", "だめ")),
        (#"{"type":"error","error":{"code":"invalid_argument","message":"だめ"}}"#, .error(id: nil, "だめ")),
        (#"{"type":"cancelled","id":"3"}"#, .cancelled(id: "3")),
        (#"{"type":"progress","id":"3","done":0.5}"#, .other),
        (#"{"type":"これから足される種類"}"#, .other)
    ])
    func parse(line: String, expected: SpeechWorkerProtocol.Message) throws {
        #expect(try SpeechWorkerProtocol.parse(Data(line.utf8)) == expected)
    }

    @Test("JSON のオブジェクトでない行は誤りにする")
    func parseDefect() {
        #expect(throws: SpeechWorkerProtocol.ParseError.notJSONObject) {
            try SpeechWorkerProtocol.parse(Data("読み込み中です".utf8))
        }
    }

    @Test("行の途中で届いた分は、次に届くまで持っておく")
    func lineBuffer() {
        var buffer = JSONLineBuffer()
        #expect(buffer.append(Data("{\"a\":".utf8)).isEmpty)
        #expect(buffer.append(Data("1}\n{\"b\":2}\n{\"c".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}", "{\"b\":2}"])
        #expect(buffer.append(Data("\":3}\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"c\":3}"])
    }
}
