import Foundation
import Observation
import os
import TsuzuriCore
import TsuzuriEngines

/// Mac 内の認識。Soniox が失敗したときの予備と、「Mac 内だけ」の切り替え先に使う。
/// WhisperKit か Haas-ja を選び、選んだ方だけを読み込む。読み込みに数秒かかるので、起動したら裏で読み込んでおく。モデルは取得しない
@Observable
final class LocalRecognizer {
    enum State: Equatable {
        case notLoaded
        case loading
        case ready
        case unavailable(String)
    }

    private(set) var state: State = .notLoaded
    private(set) var choice: LocalEngineChoice
    @ObservationIgnored private static let logger = Logger(subsystem: "work.ameku.Tsuzuri", category: "local")
    @ObservationIgnored private var loading: Task<LoadedEngine?, Never>?
    /// 読み込みを始めるたびに増やす。切り替えたあとに終わった前の読み込みは、状態に書かない
    @ObservationIgnored private var generation = 0

    init(choice: LocalEngineChoice) {
        self.choice = choice
    }

    var isAvailable: Bool {
        if case .unavailable = state { return false }
        return true
    }

    /// 使う認識を替える。前の方を片付けて、選んだ方を裏で読み込む
    func use(_ choice: LocalEngineChoice) {
        guard choice != self.choice else { return }
        self.choice = choice
        let previous = loading
        loading = nil
        Task { await previous?.value?.shutdown() }
        prewarm()
    }

    /// 裏で読み込みを始める。何度呼んでもよい
    func prewarm() {
        guard loading == nil else { return }
        generation += 1
        let current = generation
        let choice = choice
        state = .loading
        loading = Task {
            do {
                let engine = try await Task.detached(priority: .utility) {
                    try await LoadedEngine.load(choice)
                }.value
                if current == generation { state = .ready }
                Self.logger.info("Mac 内の認識を読み込みました")
                return engine
            } catch {
                if current == generation { state = .unavailable("\(error)") }
                Self.logger.error("Mac 内の認識を読み込めません: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    /// 録音を文字にする。読み込みが終わっていなければ待つ
    func transcribe(_ samples: [Float], hints: [DictionaryEntry]) async throws -> String {
        guard let engine = await loadedEngine() else {
            throw LocalRecognizerError.unavailable(stateDescription)
        }
        return try await Task.detached(priority: .userInitiated) {
            try await engine.transcribe(samples: samples, hints: hints)
        }.value
    }

    /// 読み込めなかった(そのあと入れたのかもしれない)か、speech worker が終わっていたら、読み込み直す
    private func loadedEngine() async -> LoadedEngine? {
        prewarm()
        if let engine = await loading?.value, engine.isRunning { return engine }
        loading = nil
        prewarm()
        return await loading?.value
    }

    var stateDescription: String {
        switch state {
        case .notLoaded: "まだ読み込んでいません"
        case .loading: "読み込んでいます"
        case .ready: "使えます(\(choice.label))"
        case let .unavailable(reason): "使えません(\(reason))"
        }
    }
}

/// 読み込んだ Mac 内の認識
nonisolated private enum LoadedEngine: Sendable {
    case whisperKit(WhisperKitEngine)
    case haas(HaasEngine)

    static func load(_ choice: LocalEngineChoice) async throws -> LoadedEngine {
        switch choice {
        case .whisperKit: .whisperKit(try await WhisperKitEngine.load(model: WhisperKitEngine.defaultModel, allowDownload: false))
        case .haas: .haas(try await HaasEngine.load())
        }
    }

    var isRunning: Bool {
        switch self {
        case .whisperKit: true
        case let .haas(engine): engine.isRunning
        }
    }

    func transcribe(samples: [Float], hints: [DictionaryEntry]) async throws -> String {
        switch self {
        case let .whisperKit(engine):
            try await engine.transcribe(samples: samples, terms: hints.prefix(WhisperKitEngine.hintLimit).map(\.surface)).text
        case let .haas(engine):
            try await engine.transcribe(samples: samples, hints: hints).text
        }
    }

    /// 使っていたメモリを手放す。WhisperKit は参照がなくなれば手放すので、することはない
    func shutdown() {
        if case let .haas(engine) = self { engine.shutdown() }
    }
}

enum LocalRecognizerError: Error, CustomStringConvertible {
    case unavailable(String)

    var description: String {
        switch self {
        case let .unavailable(reason): "Mac 内の認識が\(reason)"
        }
    }
}
