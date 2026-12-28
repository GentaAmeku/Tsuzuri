/// speech.cpp の版。`speech --version` の「speech.cpp 0.20.3, C API 4.9」から読み、数として比べる(0.9 は 0.20 より古い)
public struct SpeechVersion: Comparable, Sendable, CustomStringConvertible {
    private let numbers: [Int]

    public init(_ major: Int, _ minor: Int, _ patch: Int) {
        numbers = [major, minor, patch]
    }

    /// 版を読めなければ nil
    public init?(versionOutput: String) {
        guard let match = versionOutput.prefixMatch(of: /speech\.cpp (\d+)\.(\d+)\.(\d+)/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else { return nil }
        self.init(major, minor, patch)
    }

    public var description: String { numbers.map(String.init).joined(separator: ".") }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.numbers.lexicographicallyPrecedes(rhs.numbers)
    }
}
