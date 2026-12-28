import Foundation
import Testing
import TsuzuriCore
@testable import TsuzuriEngines

/// 使い捨てのホームに、見せかけの speech とモデルを置く
private struct FakeHome: ~Copyable {
    let url = FileManager.default.temporaryDirectory.appending(path: "haas-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(version: String = "echo 'speech.cpp 0.20.3, C API 4.9'", modelSize: Int? = HaasEngine.modelSize) throws {
        let speech = url.appending(path: ".local/bin/speech")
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
        (nil, HaasEngineError.modelNotDownloaded),
        (0, .modelDamaged),
        (HaasEngine.modelSize - 1, .modelDamaged)
    ])
    func checksModel(size: Int?, expected: HaasEngineError) async throws {
        let home = try FakeHome(modelSize: size)
        let url = home.url
        await #expect(throws: expected) { try await HaasEngine.load(home: url) }
    }

    @Test("大きさが合っていても worker がモデルを読めなければ、取り直しを案内する")
    func unreadableModel() async throws {
        let home = try FakeHome(version: "echo 'speech.cpp 0.20.0, C API 4.9'")
        let url = home.url
        await #expect(throws: HaasEngineError.modelDamaged) { try await HaasEngine.load(home: url) }
    }
}
