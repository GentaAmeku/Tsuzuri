import Foundation
import TsuzuriCore

public enum HaasEngineError: Error, Equatable, CustomStringConvertible {
    case speechNotInstalled
    /// 版が古いか、確かめられない(nil)
    case speechTooOld(SpeechVersion?)
    /// どちらも、直すのに使う `speech` の場所を持つ
    case modelNotDownloaded(speech: URL)
    case modelDamaged(speech: URL)
    case unsupportedProtocol(Int)
    case failedToStart(String)
    case workerExited
    case timedOut(seconds: Double)
    case recognition(String)

    public var description: String {
        switch self {
        case .speechNotInstalled:
            "speech.cpp の speech が見つかりません(SETUP の節6のとおりに入れてください)"
        case let .speechTooOld(version):
            "\(version.map { "speech.cpp \($0) は古く" } ?? "speech.cpp の版を確かめられず")、Haas-ja-v1.5 を動かせません(\(HaasEngine.minimumSpeechVersion) 以降が要ります。SETUP の節6のとおりに上げてください)"
        case let .modelNotDownloaded(speech):
            "Haas-ja-v1.5 のモデルがありません(約0.68GB。ターミナルで \(HaasEngine.modelCommand("pull", speech: speech)) を実行して取得します。SETUP の節6)"
        case let .modelDamaged(speech):
            "Haas-ja-v1.5 のモデルが壊れています(ターミナルで \(HaasEngine.modelCommand("rm", speech: speech)) を実行して消してから、\(HaasEngine.modelCommand("pull", speech: speech)) で取り直してください)"
        case let .unsupportedProtocol(version):
            "この speech の worker(protocol \(version))には対応していません(protocol \(SpeechWorkerProtocol.version) の版を入れてください)"
        case let .failedToStart(reason):
            "speech worker を起動できません(\(reason))"
        case .workerExited:
            "speech worker が途中で終わりました"
        case let .timedOut(seconds):
            "speech worker が\(Int(seconds))秒たっても答えません"
        case let .recognition(reason):
            "Haas-ja で認識できません(\(reason))"
        }
    }
}

/// Mac 内の認識の Haas-ja。speech.cpp の `speech worker` を別のプロセスとして起動し、標準入出力でやり取りする。
/// モデルはパスで渡すので、取得も通信も起きない(設計書「Mac 内の認識は、WhisperKit と Haas-ja から選べる」)
public final class HaasEngine: @unchecked Sendable {
    public static let modelName = "Haas-629M-ja-v1.5-Q8_0"
    /// `speech pull haas-ja-v1.5` の置き場所(途中のフォルダの名前は SHA-256)と大きさ。`scripts/doctor.sh` の `HAAS_MODEL_PATH`・`HAAS_MODEL_SIZE` とそろえる
    static let modelPath = "Library/Caches/speech.cpp/models/sakasegawa--Haas-ja-v1.5-GGUF/33e969d6609e7f511b2bdadbbe32630ce86ec68f179c9d8ee51639d07aea294b/Haas-629M-ja-v1.5-Q8_0.gguf"
    static let modelSize = 683_840_800
    /// v1.5 のモデルを読める最初の版。`scripts/doctor.sh` の `SPEECH_MIN` とそろえる
    static let minimumSpeechVersion = SpeechVersion(0, 20, 0)
    /// `speech --version` の待ちの上限
    static let versionTimeout = 10.0
    /// 起動の待ちの上限。初回はモデルの読み込みと GPU の準備で十数秒かかる
    static let startTimeout = 120.0
    /// 1回の要求(15秒以下の音声)の待ちの上限。ふつうは1秒ほどで返る
    static let requestTimeout = 30.0
    /// 1行で送る標本の数(1秒分)
    static let samplesPerLine = Int(AudioFile.sampleRate)

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    /// 書くのは pipe が詰まると待たされるので、呼び出し元を止めない専用の列で行う
    private let writer = DispatchQueue(label: "work.ameku.Tsuzuri.haas-writer")
    private let lock = NSLock()
    private var buffer = JSONLineBuffer()
    private var starting: CheckedContinuation<Void, any Error>?
    private var waiting: [String: CheckedContinuation<String, any Error>] = [:]
    private var nextID = 0
    /// 終わった理由。これが入ったあとの要求はすぐ失敗にする
    private var finished: HaasEngineError?

    private init() {}

    /// `speech worker` を起動し、モデルの読み込みが終わるまで待つ。`speech` もモデルも取得しない
    public static func load() async throws -> HaasEngine {
        try await load(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func load(home: URL) async throws -> HaasEngine {
        guard let speech = speechExecutable(home: home) else { throw HaasEngineError.speechNotInstalled }
        let version = await version(of: speech, home: home)
        guard let version, version >= minimumSpeechVersion else { throw HaasEngineError.speechTooOld(version) }
        let model = try modelFile(home: home, speech: speech)
        let engine = HaasEngine()
        try await engine.start(speech: speech, model: model, home: home)
        return engine
    }

    /// GUI のアプリには本人のシェルの PATH が届かないので、決めた場所だけを見る
    public static func speechExecutable(home: URL) -> URL? {
        let candidates = [
            home.appending(path: ".local/bin/speech"),
            URL(filePath: "/opt/homebrew/bin/speech"),
            URL(filePath: "/usr/local/bin/speech")
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// `speech pull` の置き場所にある、評価で確かめたモデルのファイル。取得が途中で切れたものや空のものは大きさで見分ける
    /// (中身の照合は 0.7GB を読むので、起動のたびにはしない。読めない中身なら worker が断る)
    static func modelFile(home: URL, speech: URL) throws(HaasEngineError) -> URL {
        let url = home.appending(path: modelPath)
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
            throw .modelNotDownloaded(speech: speech)
        }
        guard values.isRegularFile == true, values.fileSize == modelSize else { throw .modelDamaged(speech: speech) }
        return url
    }

    /// 案内に出すコマンド。アプリが使うのと同じ `speech` を呼び、アプリが見る既定の置き場所に効くよう `SPEECH_MODEL_DIR` を外す
    static func modelCommand(_ subcommand: String, speech: URL) -> String {
        "env -u SPEECH_MODEL_DIR '\(speech.path)' \(subcommand) haas-ja-v1.5"
    }

    /// `speech --version` で版を調べる(数十ミリ秒。読み込みのときに1回だけ)。失敗で終わったか、答えないか、読めなければ nil
    static func version(of speech: URL, home: URL) async -> SpeechVersion? {
        let process = Process()
        let output = Pipe()
        process.executableURL = speech
        process.arguments = ["--version"]
        process.environment = environment(home: home)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let succeeded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationReason == .exit && $0.terminationStatus == 0) }
            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + versionTimeout) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
            }
        }
        guard succeeded else { return nil }
        // 1行だけの答えなので、終わってから読んでも pipe は詰まらない。
        // 子のプロセスが標準出力を持ち続けていても待たないよう、今届いている分だけを読む
        let descriptor = output.fileHandleForReading.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = read(descriptor, &bytes, bytes.count)
        return SpeechVersion(versionOutput: String(decoding: bytes.prefix(max(0, count)), as: UTF8.self))
    }

    /// 本人の環境の変数は渡さない。更新の確認も切っておく
    private static func environment(home: URL) -> [String: String] {
        ["HOME": home.path, "SPEECH_NO_UPDATE_CHECK": "1"]
    }

    public var isRunning: Bool {
        lock.withLock { finished == nil } && process.isRunning
    }

    /// `speech worker` を終わらせる。使っていたメモリもなくなる
    public func shutdown() {
        fail(with: .workerExited)
    }

    /// 録音を文字にする。長い録音は静かな所で15秒以下に区切り、順に文字にしてつなぐ
    /// (設計書「Mac 内の長い録音は、15秒以下に区切って認識する」)
    public func transcribe(samples: [Float], hints: [DictionaryEntry]) async throws -> Transcription {
        let keywords = HaasKeywords.text(for: hints)
        let startedAt = ContinuousClock.now
        let ranges = AudioChunks.ranges(in: samples, sampleRate: AudioFile.sampleRate)
        var text = ""
        for range in ranges {
            // 区切ったあとの無音だけの切れ端は渡さない
            if ranges.count > 1, !SpeechPresence.hasSpeech(Array(samples[range])) { continue }
            text += try await recognize(samples[range], keywords: keywords)
        }
        return Transcription(text: text, latencySeconds: (ContinuousClock.now - startedAt).seconds)
    }

    private func start(speech: URL, model: URL, home: URL) async throws {
        process.executableURL = speech
        process.arguments = ["worker", model.path]
        process.environment = Self.environment(home: home)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // 相手が終わったあとに書いても、アプリごと落ちないようにする(書いた側の誤りとして受け取る)
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self?.fail(with: .workerExited)
            } else {
                self?.receive(data)
            }
        }
        // 終わる直前に書いた理由(fatal)を先に読めるよう、少し待つ。ふつうは標準出力の終わりで先に気づく
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in self?.fail(with: .workerExited) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.withLock { starting = continuation }
            do {
                try process.run()
            } catch {
                fail(with: .failedToStart("\(error)"))
                return
            }
            failIfStillStarting(after: Self.startTimeout)
        }
    }

    private func recognize(_ samples: ArraySlice<Float>, keywords: String) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
            let id: String? = lock.withLock {
                guard finished == nil else { return nil }
                nextID += 1
                let id = String(nextID)
                waiting[id] = continuation
                return id
            }
            guard let id else {
                continuation.resume(throwing: lock.withLock { finished } ?? .workerExited)
                return
            }
            send(id: id, samples: samples, keywords: keywords)
            failIfStillWaiting(id, after: Self.requestTimeout)
        }
    }

    private func send(id: String, samples: ArraySlice<Float>, keywords: String) {
        writer.async { [self] in
            do {
                var seq = 0
                var start = samples.startIndex
                while start < samples.endIndex {
                    let end = min(start + Self.samplesPerLine, samples.endIndex)
                    try input.fileHandleForWriting.write(contentsOf: SpeechWorkerProtocol.chunkLine(id: id, seq: seq, samples: samples[start..<end]))
                    seq += 1
                    start = end
                }
                try input.fileHandleForWriting.write(contentsOf: SpeechWorkerProtocol.transcribeLine(id: id, sampleRate: Int(AudioFile.sampleRate), keywords: keywords))
            } catch {
                fail(with: .workerExited)
            }
        }
    }

    private func receive(_ data: Data) {
        let lines = lock.withLock { buffer.append(data) }
        for line in lines {
            guard let message = try? SpeechWorkerProtocol.parse(line) else {
                fail(with: .recognition("worker の答えを読めません"))
                return
            }
            handle(message)
        }
    }

    private func handle(_ message: SpeechWorkerProtocol.Message) {
        switch message {
        case let .ready(version):
            guard version == SpeechWorkerProtocol.version else {
                fail(with: .unsupportedProtocol(version))
                return
            }
            lock.withLock {
                defer { starting = nil }
                return starting
            }?.resume()
        case let .fatal(code, reason):
            fail(with: code == "model_file" ? .modelDamaged(speech: process.executableURL ?? URL(filePath: "speech")) : .failedToStart(reason))
        case let .end(id, text):
            take(id)?.resume(returning: text)
        case let .error(id?, reason):
            take(id)?.resume(throwing: HaasEngineError.recognition(reason))
        case let .error(nil, reason):
            fail(with: .recognition(reason))
        case let .cancelled(id):
            take(id)?.resume(throwing: HaasEngineError.recognition("取り消されました"))
        case .other:
            break
        }
    }

    private func take(_ id: String) -> CheckedContinuation<String, any Error>? {
        lock.withLock { waiting.removeValue(forKey: id) }
    }

    private func failIfStillStarting(after seconds: Double) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, lock.withLock({ starting != nil }) else { return }
            fail(with: .timedOut(seconds: seconds))
        }
    }

    private func failIfStillWaiting(_ id: String, after seconds: Double) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, lock.withLock({ waiting[id] != nil }) else { return }
            fail(with: .timedOut(seconds: seconds))
        }
    }

    /// 終わらせて、待っているものをすべて失敗にする。何度呼んでもよい
    private func fail(with error: HaasEngineError) {
        let (start, requests): (CheckedContinuation<Void, any Error>?, [CheckedContinuation<String, any Error>]) = lock.withLock {
            if finished == nil { finished = error }
            defer {
                starting = nil
                waiting = [:]
            }
            return (starting, Array(waiting.values))
        }
        start?.resume(throwing: error)
        requests.forEach { $0.resume(throwing: error) }
        if process.isRunning { process.terminate() }
    }
}
