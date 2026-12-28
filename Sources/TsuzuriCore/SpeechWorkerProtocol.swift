import Foundation

/// `speech worker`(speech.cpp)とやり取りする JSON Lines の形(protocol 4)。
/// 1行に JSON のオブジェクトを1つ書き、音声は16ビットの PCM を base64 にして渡す
public enum SpeechWorkerProtocol {
    public static let version = 4

    public enum Message: Equatable, Sendable {
        case ready(protocolVersion: Int)
        /// 起動できなかった。`code` は誤りの種類(`model_file` は、モデルのファイルを読めない)
        case fatal(code: String?, String)
        case end(id: String, text: String)
        /// `id` の無いものは、どの要求にも結び付かない誤り
        case error(id: String?, String)
        case cancelled(id: String)
        /// 途中経過や、この版で知らない種類。読み飛ばしてよい
        case other
    }

    public enum ParseError: Error, Equatable {
        case notJSONObject
    }

    /// 音声の1片。`samples` は -1〜1 の小数で、1.0 を超える分は 16ビットの範囲に収める
    public static func chunkLine(id: String, seq: Int, samples: ArraySlice<Float>) -> Data {
        line(["type": "chunk", "id": id, "seq": seq, "pcm": pcm16Base64(samples)])
    }

    /// 音声を渡し終えた合図。これで要求が始まる。語のヒントが空なら `keywords` を送らない
    public static func transcribeLine(id: String, sampleRate: Int, keywords: String) -> Data {
        var fields: [String: Any] = ["type": "transcribe", "id": id, "sample_rate": sampleRate]
        if !keywords.isEmpty { fields["keywords"] = keywords }
        return line(fields)
    }

    /// 16ビットのリトルエンディアンにして base64 にする。worker は x / 32768 で読むので、32768 を掛ける
    static func pcm16Base64(_ samples: ArraySlice<Float>) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(samples.count * 2)
        for sample in samples {
            let value = Int16(max(-32768, min(32767, (sample * 32768).rounded())))
            let unsigned = UInt16(bitPattern: value)
            bytes.append(UInt8(unsigned & 0xFF))
            bytes.append(UInt8(unsigned >> 8))
        }
        return Data(bytes).base64EncodedString()
    }

    private static func line(_ fields: [String: Any]) -> Data {
        // 中身は文字列と整数だけなので、失敗しない
        var data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    private struct RawMessage: Decodable {
        struct RawError: Decodable {
            let code: String?
            let message: String?
        }

        let type: String
        let id: String?
        let `protocol`: Int?
        let text: String?
        let error: RawError?
    }

    /// stdout の1行を読む。JSON のオブジェクトでない行は、worker の欠陥として誤りにする(公式の文書の決まり)
    public static func parse(_ line: Data) throws -> Message {
        guard let raw = try? JSONDecoder().decode(RawMessage.self, from: line) else {
            throw ParseError.notJSONObject
        }
        switch raw.type {
        case "ready":
            return .ready(protocolVersion: raw.protocol ?? 0)
        case "fatal":
            return .fatal(code: raw.error?.code, raw.error?.message ?? "理由は分かりません")
        case "end":
            guard let id = raw.id else { return .other }
            return .end(id: id, text: raw.text ?? "")
        case "error":
            return .error(id: raw.id, raw.error?.message ?? "理由は分かりません")
        case "cancelled":
            guard let id = raw.id else { return .other }
            return .cancelled(id: id)
        default:
            return .other
        }
    }
}

/// 届いたバイト列を行に分ける。行の途中で届いた分は、次に届くまで持っておく
public struct JSONLineBuffer: Sendable {
    private var pending = Data()

    public init() {}

    public mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let end = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<end]
            if !line.isEmpty { lines.append(Data(line)) }
            pending = Data(pending[pending.index(after: end)...])
        }
        return lines
    }
}
