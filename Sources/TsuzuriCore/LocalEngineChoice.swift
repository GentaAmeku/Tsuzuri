/// Mac 内で貼る文字を作る認識(設計書「Mac 内の認識は、WhisperKit と Haas-ja から選べる」)。
/// `rawValue` は設定に残す値で、履歴の認識の欄にも同じ値を書く
public enum LocalEngineChoice: String, CaseIterable, Sendable {
    case whisperKit = "whisperkit"
    case haas

    public var label: String {
        switch self {
        case .whisperKit: "WhisperKit"
        case .haas: "Haas-ja"
        }
    }
}
