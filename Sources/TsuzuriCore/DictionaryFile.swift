/// 辞書(`dictionary.json`)の形。設計書の「辞書の形と使い方」に合わせる
public struct DictionaryFile: Codable, Sendable, Equatable {
    public let version: Int
    public let entries: [DictionaryEntry]
    public let fillers: [String]

    public init(version: Int, entries: [DictionaryEntry], fillers: [String]) {
        self.version = version
        self.entries = entries
        self.fillers = fillers
    }

    /// 認識へのヒントに渡す語(`hint` が true のもの)
    public var hintTerms: [String] {
        entries.filter(\.hint).map(\.surface)
    }

    /// 正しい表記の一覧(用語正答率の対象)
    public var surfaces: [String] {
        entries.map(\.surface)
    }
}

public struct DictionaryEntry: Codable, Sendable, Hashable {
    public let surface: String
    /// 置き換え元。この字で出たら表記に直す(同じ語の化けた表記をまとめる)
    public let from: [String]
    /// 読み(カタカナ)。Haas-ja へのヒントにだけ使い、置き換えには使わない(段階5)。ファイルでは省略できる
    public let readings: [String]
    public let hint: Bool
    public let pinned: Bool
    public let source: Source

    public enum Source: String, Codable, Sendable {
        case manual
        case auto
    }

    public init(surface: String, from: [String], readings: [String] = [], hint: Bool, pinned: Bool, source: Source) {
        self.surface = surface
        self.from = from
        self.readings = readings
        self.hint = hint
        self.pinned = pinned
        self.source = source
    }

    enum CodingKeys: String, CodingKey {
        case surface, from, readings, hint, pinned, source
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        surface = try container.decode(String.self, forKey: .surface)
        from = try container.decodeIfPresent([String].self, forKey: .from) ?? []
        readings = try container.decodeIfPresent([String].self, forKey: .readings) ?? []
        hint = try container.decodeIfPresent(Bool.self, forKey: .hint) ?? true
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        source = try container.decodeIfPresent(Source.self, forKey: .source) ?? .manual
    }

    /// 読みが無い語は `readings` を書かない(今までのファイルと同じ形に保つ)
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(surface, forKey: .surface)
        try container.encode(from, forKey: .from)
        if !readings.isEmpty { try container.encode(readings, forKey: .readings) }
        try container.encode(hint, forKey: .hint)
        try container.encode(pinned, forKey: .pinned)
        try container.encode(source, forKey: .source)
    }

    /// 一部だけ変えた写し
    public func with(
        surface: String? = nil, from: [String]? = nil, readings: [String]? = nil,
        hint: Bool? = nil, pinned: Bool? = nil, source: Source? = nil
    ) -> DictionaryEntry {
        DictionaryEntry(
            surface: surface ?? self.surface, from: from ?? self.from, readings: readings ?? self.readings,
            hint: hint ?? self.hint, pinned: pinned ?? self.pinned, source: source ?? self.source
        )
    }

    /// Haas-ja に渡す読み。読みの欄と、置き換え元のカタカナ(空白・中黒を除く)を重ならないように並べる
    public var hintReadings: [String] {
        var result: [String] = []
        let katakanaFrom = from.filter { TermReplacer.kind(of: $0) == .katakana }
        for reading in readings + katakanaFrom {
            let compact = reading.filter { $0 != " " && $0 != "・" }
            if !compact.isEmpty, !result.contains(compact) { result.append(compact) }
        }
        return result
    }
}
