import XCTest
@testable import MacWisprCore

final class UserNoticeTests: XCTestCase {
    private let samples: [(String, UserNotice.Context)] = [
        ("The Internet connection appears to be offline.", .setup),
        ("speech runtime exited during load", .setup),
        ("error: failed to fetch https://pypi.org: dns error", .setup),
        ("checksum mismatch for model.safetensors from github.com", .setup),
        ("write failed: No space left on device", .setup),
        ("[METAL] Command buffer execution failed: Insufficient Memory", .transcription),
        ("Traceback (most recent call last): RuntimeError: boom", .transcription),
        ("Cohere Nano: load failed: MetalFailure", .meeting),
    ]

    func testRawErrorNeverReachesTheMessage() {
        for (raw, context) in samples {
            let n = UserNotice.from(raw, context: context)
            XCTAssertEqual(n.details, raw)
            XCTAssertFalse(n.title.contains(raw))
            XCTAssertFalse(n.message.contains(raw))
            XCTAssertLessThanOrEqual(n.title.count, 40, n.title)
            XCTAssertLessThanOrEqual(n.actions.count, 2, raw)
        }
    }

    func testCauseDecidesTheFix() {
        func title(_ i: Int) -> String { UserNotice.from(samples[i].0, context: samples[i].1).title }
        XCTAssertEqual(title(0), "Download interrupted")
        XCTAssertEqual(title(1), "Speech model couldn’t start")
        XCTAssertEqual(title(2), "Download interrupted")
        XCTAssertEqual(title(3), "The speech model is damaged")
        XCTAssertEqual(title(4), "Your disk is full")
        XCTAssertEqual(title(5), "Not enough free memory")
        XCTAssertEqual(title(6), "Couldn’t write that down")
        XCTAssertEqual(title(7), "Couldn’t transcribe this meeting")
    }

    func testNoticesNeverSuggestRemovedFeatures() {
        let all = samples.map { UserNotice.from($0.0, context: $0.1) }
            + [.nothingHeard, .noAudio, .needsAccessibility, .secureInput, .outOfMemory, .modelNotSetUp, .gettingReady(status: "")]
        for n in all {
            for gone in ["Grok", "OpenAI", "Qwen", "API key"] {
                XCTAssertFalse((n.title + n.message).contains(gone), n.title)
            }
        }
    }

    /// #75: a banner with a fix must not vanish before it can be clicked.
    func testProblemWithAFixStays() {
        XCTAssertNil(UserNotice.outOfMemory.autoHideSeconds)
        XCTAssertNil(UserNotice.noAudio.autoHideSeconds)
        XCTAssertNotNil(UserNotice.nothingHeard.autoHideSeconds)
        XCTAssertNotNil(UserNotice.needsAccessibility.autoHideSeconds)
    }
}

final class CohereNanoPackTests: XCTestCase {
    func testManifest() {
        XCTAssertEqual(CohereNanoPack.files.count, 4)
        XCTAssertTrue(CohereNanoPack.files.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 })
        XCTAssertTrue(CohereNanoPack.mirrors.allSatisfy { $0.scheme == "https" && $0.absoluteString.hasSuffix("/") })
    }

    func testIncompleteFolderIsNotReady() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(CohereNanoPack.isComplete(at: dir))
        for f in CohereNanoPack.files {
            try Data("partial".utf8).write(to: dir.appendingPathComponent(f.name))
        }
        XCTAssertFalse(CohereNanoPack.isComplete(at: dir))
    }

    func testLanguageOption() {
        XCTAssertEqual(CohereNanoPack.languageOption(nil), "auto")
        XCTAssertEqual(CohereNanoPack.languageOption("en-US"), "en")
        XCTAssertEqual(CohereNanoPack.languageOption("sv"), "auto")
    }

    func testSpeechGate() {
        XCTAssertFalse(SpeechGate.mayContainSpeech([Float](repeating: 0.5, count: 1_600)))
        XCTAssertFalse(SpeechGate.mayContainSpeech([Float](repeating: 0, count: 32_000)))
        XCTAssertTrue(SpeechGate.mayContainSpeech([Float](repeating: 0.01, count: 8_000)))
    }
}
