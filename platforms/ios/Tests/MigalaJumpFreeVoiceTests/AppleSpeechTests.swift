import Foundation
import MigalaCoreKit
import XCTest
@testable import MigalaJumpFreeVoice

final class AppleSpeechTests: XCTestCase {
    func testFinalCanReviseTheWholePartialAndBeConsumedOnlyOnce() throws {
        let utterance = SpeechRecognitionUtterance()
        XCTAssertEqual(utterance.receive("今天去医院。"), .preview("今天去医院。"))
        XCTAssertEqual(utterance.receive("明天去，记得带卡。", isFinal: true), .preview("明天去，记得带卡。"))
        XCTAssertEqual(utterance.completed.wait(timeout: .now()), .success)
        XCTAssertNil(utterance.receive("过期的预览"))
        XCTAssertNil(utterance.receive("重复的末次回调", isFinal: true))
        XCTAssertEqual(try utterance.takeTranscript(), "明天去，记得带卡。")
        XCTAssertNil(try utterance.takeTranscript())
    }

    func testTimeoutUsesOnePartialAndIgnoresLateFinal() throws {
        let utterance = SpeechRecognitionUtterance()
        _ = utterance.receive("已经有预览。")
        XCTAssertEqual(utterance.completed.wait(timeout: .now()), .timedOut)
        XCTAssertEqual(try utterance.takeTranscript(), "已经有预览。")
        XCTAssertNil(utterance.receive("已经有预览，稍后会结束。", isFinal: true))
        XCTAssertNil(try utterance.takeTranscript())
    }

    func testCancelDiscardsPreviewAndFinal() throws {
        let utterance = SpeechRecognitionUtterance()
        _ = utterance.receive("这句即将取消。")
        utterance.cancel()
        XCTAssertNil(utterance.receive("这句已经取消。", isFinal: true))
        XCTAssertNil(try utterance.takeTranscript())
    }

    func testServiceFailureDoesNotCommitPartial() {
        let utterance = SpeechRecognitionUtterance()
        _ = utterance.receive("还未完成")
        XCTAssertEqual(utterance.receive(nil, error: CocoaError(.fileReadUnknown)), .failure)
        XCTAssertEqual(utterance.completed.wait(timeout: .now()), .success)
        XCTAssertThrowsError(try utterance.takeTranscript())
    }

    func testOnlyStripsSentenceTerminatorsAtTheEnd() {
        let examples = [
            ("今天晴。明天下雨？！  \n", "今天晴。明天下雨"),
            ("Hello, world. How are you?!", "Hello, world. How are you"),
            ("  … 。！?  ", ""),
            ("，、‘’。！？", ""),
            ("等一下……", "等一下"),
            ("3.14159.", "3.14159"),
            ("42。", "42"),
            ("From the U.S.?!", "From the U.S."),
            ("Ask Dr.", "Ask Dr."),
            ("a Ph.D.", "a Ph.D."),
            ("请说“好了。”。", "请说“好了。”"),
            ("\"Okay!\".", "\"Okay!\""),
            ("收到。👍🏽！", "收到。👍🏽"),
            ("HTTP", "HTTP"),
            ("列表：", "列表："),
            ("冒号;", "冒号;"),
        ]
        for (input, expected) in examples {
            XCTAssertEqual(InputSessionCoordinator.dictationTextForCommit(input), expected, input)
        }
    }

    func testLegacyVoiceSettingsAreIgnoredWithoutRemovingFiles() throws {
        let suite = "test.tianshu.voice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let imported = root.appendingPathComponent("voice-models/existing/model.int8.onnx")
        try FileManager.default.createDirectory(at: imported.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: imported)
        defaults.set("sherpa_only", forKey: "voiceEnginePreference")
        defaults.set("persistent", forKey: "voiceStandbyPolicy")
        let legacy = ImePreferences(defaults: defaults, notifyDarwin: false)
        XCTAssertEqual(legacy.settings(), KeyboardSettings())
        legacy.save(legacy.settings())
        XCTAssertEqual(try Data(contentsOf: imported), Data([1, 2, 3]))
    }
}
