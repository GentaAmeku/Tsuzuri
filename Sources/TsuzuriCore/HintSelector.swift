import Foundation

/// 語ごとの使われ方(`usage.json` に残す。アプリだけが書く)。
/// 効き目と誤爆は、化けた表記ごとではなく語(正しい表記)の単位で数える(設計書「同じ語の揺れは、1つの語にまとめる」)
public struct TermUsage: Codable, Sendable, Equatable {
    /// 辞書に足した日時。追加したばかりの語を先にヒントへ入れるため
    public var addedAt: Date?
    /// 日ごと(yyyy-MM-dd)の使われた回数
    public var daily: [String: Int]
    public var lastUsedAt: Date?
    /// 日ごとの効き目(段階5)
    public var effects: [String: TermEffects]
    /// 化けた表記(置き換え元)ごとの、置き換えた回数と最後に出た日時
    public var variants: [String: VariantUse]
    /// 最近の例(前後20字。新しい順に3件まで)
    public var examples: [String]

    public static let exampleLimit = 3
    /// これより古い日の効き目は消す
    public static let keptDays = 90

    public init(addedAt: Date? = nil, daily: [String: Int] = [:], lastUsedAt: Date? = nil,
                effects: [String: TermEffects] = [:], variants: [String: VariantUse] = [:], examples: [String] = []) {
        self.addedAt = addedAt
        self.daily = daily
        self.lastUsedAt = lastUsedAt
        self.effects = effects
        self.variants = variants
        self.examples = examples
    }

    enum CodingKeys: String, CodingKey {
        case addedAt, daily, lastUsedAt, effects, variants, examples
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt)
        daily = try container.decodeIfPresent([String: Int].self, forKey: .daily) ?? [:]
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        effects = try container.decodeIfPresent([String: TermEffects].self, forKey: .effects) ?? [:]
        variants = try container.decodeIfPresent([String: VariantUse].self, forKey: .variants) ?? [:]
        examples = try container.decodeIfPresent([String].self, forKey: .examples) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(addedAt, forKey: .addedAt)
        try container.encode(daily, forKey: .daily)
        try container.encodeIfPresent(lastUsedAt, forKey: .lastUsedAt)
        if !effects.isEmpty { try container.encode(effects, forKey: .effects) }
        if !variants.isEmpty { try container.encode(variants, forKey: .variants) }
        if !examples.isEmpty { try container.encode(examples, forKey: .examples) }
    }

    public mutating func record(_ count: Int, at date: Date, calendar: Calendar = .current) {
        guard count > 0 else { return }
        daily[Self.dayKey(date, calendar: calendar), default: 0] += count
        lastUsedAt = date
    }

    /// 効き目を1つ数える
    public mutating func record(_ effect: TermEffects.Kind, at date: Date, calendar: Calendar = .current) {
        let day = Self.dayKey(date, calendar: calendar)
        effects[day, default: TermEffects()].add(effect)
        if let limit = calendar.date(byAdding: .day, value: -Self.keptDays, to: date) {
            let oldest = Self.dayKey(limit, calendar: calendar)
            effects = effects.filter { $0.key >= oldest }
        }
    }

    /// 化けた表記を置き換えたことを数える
    public mutating func recordVariant(_ from: String, at date: Date) {
        variants[from, default: VariantUse()].count += 1
        variants[from]?.lastSeenAt = date
    }

    /// 例を足す(同じ例は頭へ動かす)
    public mutating func addExample(_ example: String) {
        guard !example.isEmpty else { return }
        examples.removeAll { $0 == example }
        examples.insert(example, at: 0)
        examples = Array(examples.prefix(Self.exampleLimit))
    }

    /// 2つの語をまとめるとき、回数を足し合わせる
    public mutating func absorb(_ other: TermUsage) {
        for (day, count) in other.daily { daily[day, default: 0] += count }
        for (day, effect) in other.effects { effects[day, default: TermEffects()].merge(effect) }
        for (from, use) in other.variants {
            var merged = variants[from] ?? VariantUse()
            merged.count += use.count
            merged.lastSeenAt = [merged.lastSeenAt, use.lastSeenAt].compactMap { $0 }.max()
            variants[from] = merged
        }
        lastUsedAt = [lastUsedAt, other.lastUsedAt].compactMap { $0 }.max()
        addedAt = [addedAt, other.addedAt].compactMap { $0 }.min()
        for example in other.examples.reversed() where !examples.contains(example) { examples.append(example) }
        examples = Array(examples.prefix(Self.exampleLimit))
    }

    /// `now` までの `days` 日間に使われた回数
    public func count(days: Int, now: Date, calendar: Calendar = .current) -> Int {
        Self.days(days, now: now, calendar: calendar).reduce(0) { $0 + (daily[$1] ?? 0) }
    }

    /// `now` までの `days` 日間の成績
    public func stats(days: Int = HintSelector.countDays, now: Date, calendar: Calendar = .current) -> TermStats {
        var effects = TermEffects()
        for day in Self.days(days, now: now, calendar: calendar) {
            if let effect = self.effects[day] { effects.merge(effect) }
        }
        return TermStats(used: count(days: days, now: now, calendar: calendar), effects: effects, lastUsedAt: lastUsedAt)
    }

    static func days(_ days: Int, now: Date, calendar: Calendar) -> [String] {
        (0..<days).compactMap { offset in calendar.date(byAdding: .day, value: -offset, to: now).map { dayKey($0, calendar: calendar) } }
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// 1日の効き目の回数
public struct TermEffects: Codable, Sendable, Equatable {
    /// 置き換えで直した
    public var replaced: Int
    /// ヒントで直した(Haas-ja のとき、ヒントなしの認識と比べて)
    public var hintFixed: Int
    /// 誤爆の疑い(辞書に無い語が、この語に寄せられたらしい)
    public var misfire: Int
    /// 本人が直す窓でこの語に直した
    public var userFixed: Int

    public enum Kind: Sendable {
        case replaced, hintFixed, misfire, userFixed
    }

    public init(replaced: Int = 0, hintFixed: Int = 0, misfire: Int = 0, userFixed: Int = 0) {
        self.replaced = replaced
        self.hintFixed = hintFixed
        self.misfire = misfire
        self.userFixed = userFixed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        replaced = try container.decodeIfPresent(Int.self, forKey: .replaced) ?? 0
        hintFixed = try container.decodeIfPresent(Int.self, forKey: .hintFixed) ?? 0
        misfire = try container.decodeIfPresent(Int.self, forKey: .misfire) ?? 0
        userFixed = try container.decodeIfPresent(Int.self, forKey: .userFixed) ?? 0
    }

    mutating func add(_ kind: Kind) {
        switch kind {
        case .replaced: replaced += 1
        case .hintFixed: hintFixed += 1
        case .misfire: misfire += 1
        case .userFixed: userFixed += 1
        }
    }

    mutating func merge(_ other: TermEffects) {
        replaced += other.replaced
        hintFixed += other.hintFixed
        misfire += other.misfire
        userFixed += other.userFixed
    }
}

/// 化けた表記の使われ方
public struct VariantUse: Codable, Sendable, Equatable {
    public var count: Int
    public var lastSeenAt: Date?

    public init(count: Int = 0, lastSeenAt: Date? = nil) {
        self.count = count
        self.lastSeenAt = lastSeenAt
    }
}

/// 辞書の窓に出す、語ごとの30日間の成績
public struct TermStats: Sendable, Equatable {
    public let used: Int
    public let effects: TermEffects
    public let lastUsedAt: Date?

    public init(used: Int, effects: TermEffects, lastUsedAt: Date?) {
        self.used = used
        self.effects = effects
        self.lastUsedAt = lastUsedAt
    }

    /// 直した回数(置き換え・ヒント・本人)
    public var fixed: Int { effects.replaced + effects.hintFixed + effects.userFixed }

    /// 誤爆の疑いがある語か。30日で2回以上あり、ヒントで直した回数より多い(知らせるだけで、外すかは本人が選ぶ)
    public var isMisfireSuspect: Bool {
        effects.misfire >= 2 && effects.misfire > effects.hintFixed
    }
}

/// Mac 内の認識に毎回渡す語を選ぶ(設計書「語のヒントは、使っている語から選ぶ」)。
/// 本人が固定した語 → 追加して14日以内の語 → 30日間に使われた回数が多い語、の順に上限まで
public enum HintSelector {
    public static let defaultLimit = 100
    public static let recentDays = 14
    public static let countDays = 30

    public static func select(
        entries: [DictionaryEntry],
        usage: [String: TermUsage],
        now: Date,
        limit: Int = defaultLimit,
        calendar: Calendar = .current
    ) -> [String] {
        let candidates = entries.filter { $0.hint && !isResting($0, usage: usage, now: now, calendar: calendar) }
        let recentLimit = now.addingTimeInterval(-Double(recentDays) * 24 * 60 * 60)
        let pinned = candidates.filter(\.pinned)
        let recent = candidates
            .filter { !$0.pinned }
            .compactMap { entry in usage[entry.surface]?.addedAt.map { (entry, $0) } }
            .filter { $0.1 >= recentLimit }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        // 回数が同じなら、最後に使われたのが新しい順、それも同じなら辞書の順
        let ranked = candidates.enumerated().sorted { lhs, rhs in
            let left = usage[lhs.element.surface], right = usage[rhs.element.surface]
            let leftCount = left?.count(days: countDays, now: now, calendar: calendar) ?? 0
            let rightCount = right?.count(days: countDays, now: now, calendar: calendar) ?? 0
            if leftCount != rightCount { return leftCount > rightCount }
            let leftLast = left?.lastUsedAt ?? .distantPast, rightLast = right?.lastUsedAt ?? .distantPast
            if leftLast != rightLast { return leftLast > rightLast }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var selected: [String] = []
        for entry in pinned + recent + ranked where !selected.contains(entry.surface) {
            guard selected.count < limit else { break }
            selected.append(entry.surface)
        }
        return selected
    }

    /// ヒントを休んでいる語か。固定でも、追加して14日以内でもなく、30日間に一度も使われていない語は渡さない
    /// (設計書「語のヒントは、使っている語から選ぶ」。誤爆の的を減らすため)。置き換えは効き、使われれば次からヒントに戻る
    public static func isResting(_ entry: DictionaryEntry, usage: [String: TermUsage], now: Date, calendar: Calendar = .current) -> Bool {
        guard entry.hint, !entry.pinned else { return false }
        let use = usage[entry.surface]
        if let added = use?.addedAt, added >= now.addingTimeInterval(-Double(recentDays) * 24 * 60 * 60) { return false }
        return (use?.count(days: countDays, now: now, calendar: calendar) ?? 0) == 0
    }

    /// 整えたあとの文字に、辞書の語が何回出たか(使われた回数として数える)。
    /// 長い語から数え、その中の短い語(Claude Code の中の Claude)は数えない
    public static func occurrences(of surfaces: [String], in text: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        var taken: [Range<String.Index>] = []
        for surface in Set(surfaces).sorted(by: { $0.count > $1.count }) where !surface.isEmpty {
            var start = text.startIndex
            while let found = text.range(of: surface, range: start..<text.endIndex) {
                start = found.upperBound
                guard !taken.contains(where: { $0.overlaps(found) }) else { continue }
                taken.append(found)
                counts[surface, default: 0] += 1
            }
        }
        return counts
    }
}
