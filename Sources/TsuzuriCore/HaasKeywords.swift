/// Haas-ja に渡す語のヒント(`keywords`)。1語1行の `表記=読み,読み` にする。
/// 読みに使うのは、読みの欄と置き換え元のカタカナ(段階5)。読みの無い語は表記だけを渡す
public enum HaasKeywords {
    public static func text(for entries: [DictionaryEntry]) -> String {
        entries.compactMap(line(for:)).joined(separator: "\n")
    }

    static func line(for entry: DictionaryEntry) -> String? {
        // 「=」「,」や改行は `keywords` の区切りなので、含む語・読みは渡せない
        guard !entry.surface.isEmpty, !entry.surface.contains(where: { $0 == "=" || $0.isNewline }) else { return nil }
        let readings = entry.hintReadings.filter { !$0.contains(where: { $0 == "=" || $0 == "," || $0.isNewline }) }
        return readings.isEmpty ? entry.surface : entry.surface + "=" + readings.joined(separator: ",")
    }
}
