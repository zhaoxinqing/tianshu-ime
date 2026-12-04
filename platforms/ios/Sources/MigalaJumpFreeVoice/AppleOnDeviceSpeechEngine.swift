import AVFoundation
import Foundation
import Speech

/// One Apple Speech task per recording. The returned buffer sink is called by the audio tap.
@MainActor
public final class AppleOnDeviceSpeechEngine {
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognition: SpeechRecognitionUtterance?

    public nonisolated static let offlineUnavailableMessage = "系统端侧语音当前不可用。请在系统设置 → 通用 → 键盘启用听写，再用苹果键盘试一次中文听写。"

    public static var isAvailableOnDevice: Bool { resolveOnDeviceRecognizer() != nil }

    private static func resolveOnDeviceRecognizer() -> SFSpeechRecognizer? {
        for id in ["zh-CN", "zh-Hans-CN", "zh-TW", "zh-HK"] {
            if let recognizer = SFSpeechRecognizer(locale: Locale(identifier: id)),
               recognizer.supportsOnDeviceRecognition, recognizer.isAvailable {
                return recognizer
            }
        }
        if let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition, recognizer.isAvailable {
            return recognizer
        }
        return nil
    }

    public func start(
        onResult: @escaping (String, Bool) -> Void,
        onFailure: @escaping (Error) -> Void
    ) throws -> (AVAudioPCMBuffer) -> Void {
        cancel()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw EngineError.permissionRequired
        }
        guard let recognizer = Self.resolveOnDeviceRecognizer() else {
            throw EngineError.unavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        // Apple also uses this for sentence-internal commas. Strip only trailing punctuation when committing.
        request.addsPunctuation = true

        let utterance = SpeechRecognitionUtterance()
        recognition = utterance
        self.recognizer = recognizer
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.recognition === utterance else { return }
                switch utterance.receive(text, isFinal: isFinal, error: error) {
                case .preview(let text): onResult(text, isFinal)
                case .failure: if let error { onFailure(error) }
                case nil: break
                }
            }
        }
        return Self.makeBufferSink(request)
    }

    private nonisolated static func makeBufferSink(
        _ request: SFSpeechAudioBufferRecognitionRequest
    ) -> (AVAudioPCMBuffer) -> Void {
        { buffer in request.append(buffer) }
    }

    public func finish() async throws -> String? {
        guard let utterance = recognition else { return nil }
        let completion = utterance.completed
        request?.endAudio()
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Use the latest partial when the final callback exceeds the bounded wait.
                _ = completion.wait(timeout: .now() + .milliseconds(750))
                continuation.resume()
            }
        }
        guard recognition === utterance else { return nil }
        defer { cancel() }
        return try utterance.takeTranscript()
    }

    public func cancel() {
        recognition?.cancel()
        recognition = nil
        request = nil
        task?.cancel()
        task = nil
        recognizer = nil
    }

    deinit { task?.cancel() }

    public init() {}

    private enum EngineError: LocalizedError {
        case permissionRequired
        case unavailable

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return "请在系统设置中允许天枢使用语音识别。"
            case .unavailable:
                return AppleOnDeviceSpeechEngine.offlineUnavailableMessage
            }
        }
    }
}
