import Foundation
import TsuzuriCore
import TsuzuriEngines

/// 1回の音声入力。手元で録音し、止めたら音声をまとめて返す(認識は Mac 内で、止めてから行う)
final class DictationRun {
    let startedAt = Date()
    private let recorder: MicrophoneRecorder
    private var stopped = false
    private(set) var isCancelled = false

    /// 話している途中の文字を出す認識(Apple の認識)へも標本を渡す
    let tap = SampleTap()

    init(hud: RecordingHUD) {
        self.recorder = MicrophoneRecorder(onSamples: Self.forward(tap: tap, hud: hud))
    }

    /// 音声の処理の糸で呼ばれる。途中の文字の認識へ渡し、音量だけ画面へ渡す
    nonisolated private static func forward(tap: SampleTap, hud: RecordingHUD) -> @Sendable ([Float]) -> Void {
        { [weak hud] samples in
            tap.append(samples)
            let level = MicrophoneRecorder.level(of: samples)
            Task { @MainActor in hud?.level = level }
        }
    }

    func startCapture() throws {
        try recorder.start()
    }

    /// 録音を止めて音声を返す
    func stopRecording() -> [Float] {
        guard !stopped else { return [] }
        stopped = true
        return recorder.stop()
    }

    /// 取り消す(Esc・同時押し)。音声も文字も残さない
    func cancel() {
        isCancelled = true
        _ = stopRecording()
    }
}

/// 録音の標本を、あとから付く受け手へ渡す。受け手が付くまでは、録音の頭を落とさないようにためておく
nonisolated final class SampleTap: @unchecked Sendable {
    /// ためておく上限(16kHz で30秒)
    static let pendingLimit = 16_000 * 30
    private let lock = NSLock()
    private var pending: [Float] = []
    private var consumer: (@Sendable ([Float]) -> Void)?
    private var closed = false

    func append(_ samples: [Float]) {
        let consumer: (@Sendable ([Float]) -> Void)? = lock.withLock {
            guard !closed else { return nil }
            if self.consumer == nil, pending.count < Self.pendingLimit { pending += samples }
            return self.consumer
        }
        consumer?(samples)
    }

    /// 受け手を付け、ためておいた分から渡す
    func attach(_ consumer: @escaping @Sendable ([Float]) -> Void) {
        let backlog: [Float] = lock.withLock {
            guard !closed else { return [] }
            self.consumer = consumer
            defer { pending = [] }
            return pending
        }
        if !backlog.isEmpty { consumer(backlog) }
    }

    /// これ以上渡さない
    func close() {
        lock.withLock {
            closed = true
            consumer = nil
            pending = []
        }
    }
}
