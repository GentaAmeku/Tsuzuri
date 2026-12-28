import Foundation
import Testing
import TsuzuriCore
@testable import TsuzuriEngines

/// 使い捨てのホームに、見せかけの speech とモデルを置く
private struct FakeHome: ~Copyable {
    let url = FileManager.default.temporaryDirectory.appending(path: "haas-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(version: String = "echo 'speech.cpp 0.20.3, C API 4.9'", modelSize: Int? = HaasEngine.modelSize) throws {
        try FileManager.default.createDirectory(at: speech.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/sh
        if [ "$1" = --version ]; then
          \(version)
        else
          echo '{"type":"fatal","error":{"code":"model_file","message":"unreadable"}}'
          exit 1
        fi
        """.utf8).write(to: speech)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: speech.path)
        guard let modelSize else { return }
        let model = url.appending(path: HaasEngine.modelPath)
        try FileManager.default.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: model)
        // 穴あきのファイルなので、ディスクは使わない
        let handle = try FileHandle(forWritingTo: model)
        try handle.truncate(atOffset: UInt64(modelSize))
        try handle.close()
    }

    var speech: URL { url.appending(path: ".local/bin/speech") }

    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite("Haas-ja を起動する前の確かめ")
struct HaasEngineLoadTests {
    @Test("古い speech.cpp と、版を確かめられない speech.cpp は使わない", arguments: [
        ("echo 'speech.cpp 0.9.4, C API 4.0'", SpeechVersion(0, 9, 4)),
        ("echo 'speech.cpp 0.19.0, C API 4.8'", SpeechVersion(0, 19, 0)),
        ("echo 'unknown'", nil),
        (":", nil),
        ("echo 'speech.cpp 0.20.3, C API 4.9'; exit 1", nil)
    ])
    func rejectsSpeech(version: String, expected: SpeechVersion?) async throws {
        let home = try FakeHome(version: version)
        let url = home.url
        await #expect(throws: HaasEngineError.speechTooOld(expected)) { try await HaasEngine.load(home: url) }
    }

    @Test("モデルが無いのと、空や途中までのモデルを見分ける", arguments: [
        (nil, false),
        (0, true),
        (HaasEngine.modelSize - 1, true)
    ])
    func checksModel(size: Int?, damaged: Bool) async throws {
        let home = try FakeHome(modelSize: size)
        let url = home.url
        let expected: HaasEngineError = damaged ? .modelDamaged(speech: home.speech) : .modelNotDownloaded(speech: home.speech)
        await #expect(throws: expected) { try await HaasEngine.load(home: url) }
    }

    @Test("大きさが合っていても worker がモデルを読めなければ、取り直しを案内する")
    func unreadableModel() async throws {
        let home = try FakeHome(version: "echo 'speech.cpp 0.20.0, C API 4.9'")
        let url = home.url
        await #expect(throws: HaasEngineError.modelDamaged(speech: home.speech)) { try await HaasEngine.load(home: url) }
    }

    @Test("speech の子のプロセスが標準出力を持ち続けていても、版の確かめは待たずに戻る", arguments: [
        ("sleep 20 & exit 0", nil),
        ("sleep 20 & echo 'speech.cpp 0.20.3, C API 4.9'", SpeechVersion(0, 20, 3))
    ])
    func doesNotWaitForChildren(version: String, expected: SpeechVersion?) async throws {
        let home = try FakeHome(version: version)
        let startedAt = ContinuousClock.now
        #expect(await HaasEngine.version(of: home.speech, home: home.url) == expected)
        #expect(ContinuousClock.now - startedAt < .seconds(10))
    }

    @Test("取り直しの案内は、アプリが使う speech と既定の置き場所を指す")
    func modelCommands() {
        let speech = URL(filePath: "/opt/homebrew/bin/speech")
        let pull = "env -u SPEECH_MODEL_DIR '/opt/homebrew/bin/speech' pull haas-ja-v1.5"
        let remove = "env -u SPEECH_MODEL_DIR '/opt/homebrew/bin/speech' rm haas-ja-v1.5"
        #expect(HaasEngineError.modelNotDownloaded(speech: speech).description.contains(pull))
        #expect(HaasEngineError.modelDamaged(speech: speech).description.contains(pull))
        #expect(HaasEngineError.modelDamaged(speech: speech).description.contains(remove))
    }
}
