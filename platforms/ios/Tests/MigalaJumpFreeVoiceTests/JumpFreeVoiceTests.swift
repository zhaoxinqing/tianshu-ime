import Foundation
import XCTest
@testable import MigalaCoreKit
@testable import MigalaJumpFreeVoice

private final class SyntheticPcmCaptureSource: PcmCaptureSource, @unchecked Sendable {
    private var frameCallback: (@Sendable ([Int16]) -> Void)?
    private(set) var isStarted = false

    func start(onFrame: @escaping @Sendable ([Int16]) -> Void) throws {
        isStarted = true
        frameCallback = onFrame
    }

    func stop() {
        isStarted = false
        frameCallback = nil
    }

    func emitSpeechFrames(count: Int, amplitude: Int16 = 6200) {
        guard let cb = frameCallback else { return }
        let frame = (0..<800).map { idx -> Int16 in
            (idx % 8 < 4) ? amplitude : -amplitude
        }
        for _ in 0..<count {
            cb(frame)
        }
    }
}

private final class MockOfflineAsrEngine: AsrEngineProvider, @unchecked Sendable {
    var engineDisplayName: String = "SenseVoice-Small 离线"
    private let lock = NSLock()
    private var mode: VoiceIpcMode = .dictation
    private var onSegment: ((String) -> Void)?
    private(set) var receivedFramesCount = 0
    var scriptedDictationSegments: [String] = ["今天天气真不错", "我们下午三点开会"]
    var scriptedPushToTalkResult: String = "好的收到马上处理"

    func load(modelDirectory: URL?) throws {}
    func selfTest() throws {}

    func start(mode: VoiceIpcMode, onSegment: @escaping (String) -> Void) throws {
        lock.withLock {
            self.mode = mode
            self.onSegment = onSegment
            self.receivedFramesCount = 0
        }
    }

    func append(samples: [Int16]) {
        var emitSeg: String?
        var handler: ((String) -> Void)?
        lock.withLock {
            receivedFramesCount += 1
            if mode == .dictation {
                if receivedFramesCount == 3, !scriptedDictationSegments.isEmpty {
                    emitSeg = scriptedDictationSegments[0]
                    handler = onSegment
                } else if receivedFramesCount == 6, scriptedDictationSegments.count > 1 {
                    emitSeg = scriptedDictationSegments[1]
                    handler = onSegment
                }
            }
        }
        if let emitSeg, let handler {
            handler(emitSeg)
        }
    }

    func finish() -> String {
        lock.withLock {
            guard mode == .pushToTalk, receivedFramesCount > 0 else { return "" }
            return scriptedPushToTalkResult
        }
    }

    func cancel() {
        lock.withLock { onSegment = nil }
    }

    func close() {
        cancel()
    }
}

final class JumpFreeVoiceTests: XCTestCase {
    func testStandbyPrivacyGateDropsFramesUntilKeyboardStartsSession() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-jf-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let container = AppGroupContainer(customRootURL: tmpDir)
        let suiteName = "test.migala.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = ImePreferences(defaults: defaults, notifyDarwin: false)
        XCTAssertEqual(prefs.settings().voiceStandbyPolicy, .onDemandOnly)
        prefs.update { $0.voiceStandbyPolicy = .smart3Min }
        let voiceStore = VoiceModelStore(root: container.voiceModelsRoot)
        let ipc = VoiceIpcBus(container: container)

        let capture = SyntheticPcmCaptureSource()
        let mockAsr = MockOfflineAsrEngine()

        let daemon = JumpFreeVoiceDaemon(
            container: container,
            preferences: prefs,
            voiceStore: voiceStore,
            ipc: ipc,
            captureFactory: { capture },
            customEngineFactory: { (mockAsr, nil) }
        )
        defer { daemon.shutdownSync() }

        let expStandby = expectation(description: "Daemon entered standby")
        daemon.activateStandby { res in
            if case .success = res { expStandby.fulfill() }
        }
        wait(for: [expStandby], timeout: 2.0)

        XCTAssertTrue(ipc.isDaemonWarm())
        XCTAssertEqual(ipc.readState().phase, .standby)

        // Emit 40 loud microphone frames while in `.standby` -> Privacy Gate MUST drop 100% of them!
        capture.emitSpeechFrames(count: 40, amplitude: 9000)
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertEqual(mockAsr.receivedFramesCount, 0)
        XCTAssertEqual(ipc.latestSegmentSeq(), 0)
    }

    func testZeroJumpShortTapDictationAndSpacebarPushToTalkEndToEnd() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-jf-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let container = AppGroupContainer(customRootURL: tmpDir)
        let suiteName = "test.migala.e2e.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = ImePreferences(defaults: defaults, notifyDarwin: false)
        XCTAssertEqual(prefs.settings().voiceStandbyPolicy, .onDemandOnly)
        prefs.update { $0.voiceStandbyPolicy = .smart3Min }
        let voiceStore = VoiceModelStore(root: container.voiceModelsRoot)

        let capture = SyntheticPcmCaptureSource()
        let mockAsr = MockOfflineAsrEngine()

        let daemon = JumpFreeVoiceDaemon(
            container: container,
            preferences: prefs,
            voiceStore: voiceStore,
            captureFactory: { capture },
            customEngineFactory: { (mockAsr, nil) }
        )
        defer { daemon.shutdownSync() }

        let expStandby = expectation(description: "Warm standby ready")
        daemon.activateStandby { _ in expStandby.fulfill() }
        wait(for: [expStandby], timeout: 2.0)

        var committedTexts: [String] = []
        var latestUi = KeyboardVoiceClient.UiSnapshot.hidden
        var openedBootstrapURL: URL?

        let client = KeyboardVoiceClient(
            ipc: VoiceIpcBus(container: container),
            hasFullAccess: { true },
            postToMain: { block in block() },
            onUiUpdate: { snap in latestUi = snap },
            onCommitSegment: { text, autoPunct in
                let finalStr = autoPunct ? InputSessionCoordinator.punctuateDictation(text) : text
                committedTexts.append(finalStr)
            },
            onOpenBootstrapURL: { url in openedBootstrapURL = url }
        )

        // 1. Short-tap `🎤` continuous VAD dictation (ZERO jump!)
        client.handle(.voiceDown)
        client.handle(.voice)
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertNil(openedBootstrapURL, "Warm zero-jump voice MUST NOT open any URL!")
        XCTAssertTrue(latestUi.recording)

        capture.emitSpeechFrames(count: 8, amplitude: 7500)
        Thread.sleep(forTimeInterval: 0.15)
        client.drainSegments()
        XCTAssertEqual(committedTexts, ["今天天气真不错。", "我们下午三点开会。"])

        // Tap `说完了` (`.voice`) to finish dictation and return to `.standby`
        client.handle(.voice)
        Thread.sleep(forTimeInterval: 0.12)
        client.syncFromDaemonState()
        XCTAssertEqual(latestUi.status, "")
        XCTAssertEqual(daemon.ipc.readState().phase, .standby)

        // 2. Spacebar Push-to-Talk (`.voiceDown` + `.voiceHold` -> speak -> `.voiceRelease`, ZERO jump!)
        committedTexts.removeAll()
        client.handle(.voiceDown)
        client.handle(.voiceHold)
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertEqual(latestUi.status, "松开立即上屏")

        capture.emitSpeechFrames(count: 5, amplitude: 5500)
        Thread.sleep(forTimeInterval: 0.08)
        client.handle(.voiceRelease)
        Thread.sleep(forTimeInterval: 0.15)
        client.drainSegments()
        client.syncFromDaemonState()

        XCTAssertEqual(committedTexts, ["好的收到马上处理"])
        XCTAssertNil(openedBootstrapURL)
        XCTAssertEqual(daemon.ipc.readState().phase, .standby)

        // 3. Swipe-left Cancel (`.voiceCancel`) discards audio with zero text committed
        committedTexts.removeAll()
        client.handle(.voiceDown)
        client.handle(.voiceHold)
        Thread.sleep(forTimeInterval: 0.05)
        capture.emitSpeechFrames(count: 4, amplitude: 5000)
        client.handle(.voiceCancel)
        Thread.sleep(forTimeInterval: 0.10)
        client.drainSegments()
        XCTAssertTrue(committedTexts.isEmpty)
    }

    func testContinuationSpeechFilterRejectsSilenceHumAndWhiteNoise() {
        // Digital silence -> false
        XCTAssertFalse(DictationSegments.hasContinuationSpeech([Float](repeating: 0, count: 640)))

        // Slow 25 Hz hum -> false (fails slope ratio)
        let hum = (0..<640).map { i -> Float in
            0.05 * Float(sin(2.0 * Double.pi * 25.0 * Double(i) / 16000.0))
        }
        XCTAssertFalse(DictationSegments.hasContinuationSpeech(hum))

        // Synthetic voiced speech harmonic (220 Hz + 550 Hz formant) -> true
        let voiced = (0..<640).map { i -> Float in
            let t = Double(i) / 16000.0
            return Float(0.08 * sin(2.0 * .pi * 220.0 * t) + 0.05 * sin(2.0 * .pi * 550.0 * t))
        }
        XCTAssertTrue(DictationSegments.hasContinuationSpeech(voiced))
    }
}
