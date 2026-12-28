import Testing
import TsuzuriCore
@testable import TsuzuriApp

/// 門を開けるまで待たせてから失敗する、見せかけの読み込み
private actor FailingLoad {
    struct Failure: Error {}
    private(set) var count = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run() async throws -> LoadedEngine {
        count += 1
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        throw Failure()
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

@Suite("Mac 内の認識の読み込み直し")
@MainActor
struct LocalRecognizerTests {
    @Test("同じ失敗を待っていた2件は、読み込み直しを1回だけ始める")
    func sharesRetry() async {
        let load = FailingLoad()
        let recognizer = LocalRecognizer(choice: .haas) { _ in try await load.run() }
        // どちらも最初の読み込みを待ち始めてから、門を開ける
        let first = Task { try await recognizer.transcribe([], hints: []) }
        let second = Task { try await recognizer.transcribe([], hints: []) }
        await Task { await load.open() }.value
        await #expect(throws: LocalRecognizerError.self) { try await first.value }
        await #expect(throws: LocalRecognizerError.self) { try await second.value }
        #expect(await load.count == 2)
    }
}
