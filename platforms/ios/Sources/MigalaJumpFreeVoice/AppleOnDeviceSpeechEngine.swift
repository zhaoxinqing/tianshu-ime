import AVFoundation
import Foundation
import Speech

/// One Apple Speech task per recording. Call start, append, finish, and cancel on the same serial queue.
public final class AppleOnDeviceSpeechEngine {
    private static let sampleRate = 16_000
    private let lock = NSLock()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognition: SpeechRecognitionUtterance?

    public static let offlineUnavailableMessage = "请在系统设置 → 通用 → 键盘启用听写，再用苹果键盘试一次中文听写。设备或语言不支持端侧识别时，天枢语音不可用。"

    public static let offlineKeyboardHint = "在系统设置 → 通用 → 键盘启用听写，用苹果键盘试说中文。"

    public static var isAvailableOnDevice: Bool {
        resolveOnDeviceRecognizer() != nil
    }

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

    public func start(onPartial: @escaping (String) -> Void, onFailure: @escaping () -> Void) throws {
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
        lock.withLock { recognition = utterance }
        self.recognizer = recognizer
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            let update = self.lock.withLock { () -> SpeechRecognitionUtterance.Update? in
                guard self.recognition === utterance else { return nil }
                return utterance.receive(
                    result?.bestTranscription.formattedString,
                    isFinal: result?.isFinal == true,
                    error: error
                )
            }
            switch update {
            case .preview(let text): onPartial(text)
            case .failure: onFailure()
            case nil: break
            }
        }
    }

    public func append(samples: [Int16]) {
        guard let request, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let samplesOut = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            samplesOut[index] = Float(sample) / 32768
        }
        request.append(buffer)
    }

    public func finish() throws -> String? {
        guard let utterance = lock.withLock({ recognition }) else { return nil }
        defer { cancel() }
        request?.endAudio()
        // A partial is the fallback if the final callback exceeds this bounded wait.
        _ = utterance.completed.wait(timeout: .now() + .milliseconds(750))
        return try lock.withLock { try utterance.takeTranscript() }
    }

    public func cancel() {
        lock.withLock {
            recognition?.cancel()
            recognition = nil
        }
        request = nil
        task?.cancel()
        task = nil
        recognizer = nil
    }

    deinit { cancel() }

    public init() {}

    private enum EngineError: LocalizedError {
        case permissionRequired
        case unavailable

        var errorDescription: String? {
            switch self {
            case .permissionRequired:
                return "请打开天枢输入法，在离线语音区开启系统语音识别权限。"
            case .unavailable:
                return AppleOnDeviceSpeechEngine.offlineKeyboardHint
            }
        }
    }
}
