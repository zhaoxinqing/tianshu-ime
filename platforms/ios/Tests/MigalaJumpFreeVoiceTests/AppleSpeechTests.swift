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

    func testDictationHandoffOnlyPublishesAfterReleaseAndConsumesOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = VoiceIpcBus(container: AppGroupContainer(customRootURL: root), now: { 100 })
        let keyboard = VoiceIpcBus(container: AppGroupContainer(customRootURL: root), now: { 100 })
        let window = UUID(), oldID = UUID(), id = UUID()
        XCTAssertThrowsError(try keyboard.begin(window: window, request: oldID))
        try host.openWindow(id: window)
        try keyboard.begin(window: window, request: oldID)
        XCTAssertThrowsError(try keyboard.begin(window: window, request: id))
        try keyboard.cancel(request: oldID)
        try keyboard.begin(window: window, request: id)
        try host.publish(window: window, request: oldID, text: "旧结果")
        XCTAssertNil(try keyboard.take(request: oldID))
        XCTAssertTrue(try host.acknowledge(window: window, request: id))
        XCTAssertTrue(try XCTUnwrap(keyboard.current().request).capturing)
        try host.publish(window: window, request: id, text: "提前结果")
        XCTAssertNil(try keyboard.take(request: id))
        XCTAssertTrue(try keyboard.release(request: id))
        XCTAssertFalse(try host.acknowledge(window: window, request: id))
        try host.publish(window: window, request: id, text: "新结果")
        XCTAssertEqual(try keyboard.take(request: id)?.text, "新结果")
        XCTAssertNil(try keyboard.take(request: id))
    }

    func testDictationExpiryStopAndCancelledReleaseDiscardResults() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var now: TimeInterval = 100
        let host = VoiceIpcBus(container: AppGroupContainer(customRootURL: root), now: { now })
        let keyboard = VoiceIpcBus(container: AppGroupContainer(customRootURL: root), now: { now })
        let window = UUID(), lost = UUID(), cancelled = UUID(), stopped = UUID()
        try host.openWindow(id: window)
        try keyboard.begin(window: window, request: lost)
        now += 1.6
        XCTAssertFalse(try keyboard.renew(request: lost))
        XCTAssertNil(try host.current().request)
        now += 0.5
        XCTAssertThrowsError(try keyboard.begin(window: window, request: cancelled))
        XCTAssertTrue(try host.heartbeat(window: window))
        try keyboard.begin(window: window, request: cancelled)
        XCTAssertTrue(try keyboard.release(request: cancelled))
        try keyboard.cancel(request: cancelled)
        try host.publish(window: window, request: cancelled, text: "已取消")
        XCTAssertNil(try keyboard.take(request: cancelled))
        try keyboard.begin(window: window, request: stopped)
        try keyboard.requestStop(window: window)
        XCTAssertFalse(try keyboard.release(request: stopped))
        XCTAssertFalse(try host.heartbeat(window: window))
        try host.closeWindow(id: window)
        XCTAssertNil(try host.current().window)
        try host.openWindow(id: window)
        let tooLong = UUID()
        try keyboard.begin(window: window, request: tooLong)
        for _ in 0..<59 {
            now += 0.5
            XCTAssertTrue(try host.heartbeat(window: window))
            XCTAssertTrue(try keyboard.renew(request: tooLong))
        }
        now += 0.5
        XCTAssertFalse(try keyboard.renew(request: tooLong))
        XCTAssertFalse(try keyboard.release(request: tooLong))
        try host.publish(window: window, request: tooLong, text: nil, error: "已超时")
        XCTAssertEqual(try keyboard.take(request: tooLong)?.phase, .failed)
        now += VoiceIpcBus.windowSeconds
        XCTAssertNil(try host.current().window)
    }

    func testKeyboardDictationLayoutAndReadOnlyAiBadge() throws {
        let layout = KeyboardLayoutEngine(pointScale: 1)
        var state = KeyboardUiState(needsInputModeSwitchKey: true, aiModelActive: true)
        func build() -> [LayoutKey] {
            layout.build(panel: MigalaPanels.chinese, width: 390, height: 266, state: state, candidateWidth: { _ in 60 })
        }
        let keys = build()
        XCTAssertFalse(keys.contains(where: { $0.control == "tool_settings" }))
        XCTAssertNil(try XCTUnwrap(keys.first(where: { $0.control == "ai_badge" })).action)
        XCTAssertEqual(keys.first(where: { $0.control == "toolbar_mic" })?.action, .showDictation)
        XCTAssertTrue(keys.contains(where: { $0.control == "tool_dismiss" }))
        XCTAssertTrue(keys.contains(where: { $0.control == "globe_switch" }))
        XCTAssertEqual(keys.first(where: { $0.control == "space_key" })?.gesture, .cursorSlide)

        state.dictationPanel = .recording(hold: false)
        XCTAssertEqual(build().compactMap(\.action), [.cancelDictation, .finishDictation, .stopDictationWindow])
        XCTAssertEqual(build().first(where: { $0.action == .finishDictation })?.bounds.height, 48)
        state.dictationPanel = .recording(hold: true)
        XCTAssertEqual(build().compactMap(\.action), [.cancelDictation, .stopDictationWindow])
        state.privateInput = true
        XCTAssertFalse(build().contains(where: { $0.action == .showDictation || $0.action == .finishDictation }))
    }
}
