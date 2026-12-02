import AVFoundation
import Foundation
import MigalaCoreKit
import Speech

/// Zero-download local Apple Neural Engine speech recognizer strictly locked to `requiresOnDeviceRecognition = true`.
/// Guarantees 100% offline execution (refuses to run if on-device recognition is unavailable on the device),
/// allowing iOS users to use jump-free offline voice input immediately even before importing a 200 MB SenseVoice ZIP.
public final class AppleOnDeviceSpeechEngine: AsrEngineProvider {
    public let engineDisplayName: String = "iOS 原生端侧离线"

    private let locale: Locale
    private var recognizer: SFSpeechRecognizer?
    private var audioFormat: AVAudioFormat?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    private let lock = NSLock()
    private var mode: VoiceIpcMode = .dictation
    private var segmentHandler: ((String) -> Void)?
    private var latestTranscript: String = ""
    private var committedPrefixLength: Int = 0
    private var silenceFramesCount: Int = 0
    private let finishSema = DispatchSemaphore(value: 0)
    private var finishedFinal = false

    public init(locale: Locale = Locale(identifier: "zh-CN")) {
        self.locale = locale
    }

    deinit {
        close()
    }

    public static var isSupportedOnDevice: Bool {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) else { return false }
        return rec.supportsOnDeviceRecognition
    }

    public func load(modelDirectory: URL?) throws {
        guard SFSpeechRecognizer.authorizationStatus() != .denied,
              SFSpeechRecognizer.authorizationStatus() != .restricted else {
            throw AsrEngineError.onDeviceSpeechUnavailable("请在系统设置中开启天枢输入法的本地「语音识别」权限，或导入 SenseVoice 离线模型 ZIP")
        }
        guard let rec = SFSpeechRecognizer(locale: locale), rec.supportsOnDeviceRecognition else {
            throw AsrEngineError.onDeviceSpeechUnavailable("当前设备尚未就绪 iOS 端侧中文离线模型，请在「文件」导入 SenseVoice 离线 ZIP 包")
        }
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(MigalaVoiceSampleRate), channels: 1, interleaved: true) else {
            throw AsrEngineError.loadFailed("无法创建 16kHz PCM16 音频格式")
        }
        self.recognizer = rec
        self.audioFormat = fmt
    }

    public func selfTest() throws {
        if recognizer == nil {
            try load(modelDirectory: nil)
        }
    }

    public func start(mode: VoiceIpcMode, onSegment: @escaping (String) -> Void) throws {
        cancel()
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            throw AsrEngineError.onDeviceSpeechUnavailable("iOS 端侧离线语音不可用")
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        // CRITICAL PRIVACY INVARIANT: Strictly forbid server/cloud recognition!
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        if #available(iOS 16.0, macOS 13.0, *) {
            req.addsPunctuation = true
        }

        lock.withLock {
            self.mode = mode
            self.segmentHandler = onSegment
            self.latestTranscript = ""
            self.committedPrefixLength = 0
            self.silenceFramesCount = 0
            self.finishedFinal = false
            self.request = req
        }

        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            var signalDone = false
            self.lock.withLock {
                if let result {
                    self.latestTranscript = result.bestTranscription.formattedString
                    if result.isFinal {
                        self.finishedFinal = true
                        signalDone = true
                    }
                }
                if error != nil && !self.finishedFinal {
                    self.finishedFinal = true
                    signalDone = true
                }
            }
            if signalDone {
                self.finishSema.signal()
            }
        }
    }

    public func append(samples: [Int16]) {
        guard !samples.isEmpty else { return }
        let currentReq: SFSpeechAudioBufferRecognitionRequest? = lock.withLock { request }
        guard let currentReq, let audioFormat,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        if let channelData = pcmBuffer.int16ChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channelData.update(from: base, count: samples.count)
                }
            }
        }
        currentReq.append(pcmBuffer)

        // Energy-based pause segmenter for continuous dictation mode (~550ms silence = 11 × 50ms frames)
        var sumSq = 0.0
        for s in samples {
            let norm = Double(s) / 32768.0
            sumSq += norm * norm
        }
        let rmsPower = sumSq / Double(samples.count)

        var segmentToEmit: String?
        var callback: ((String) -> Void)?
        lock.withLock {
            guard mode == .dictation else { return }
            if rmsPower < 1.2e-5 {
                silenceFramesCount += 1
                if silenceFramesCount >= 11 {
                    let full = latestTranscript
                    if full.count > committedPrefixLength {
                        let startIdx = full.index(full.startIndex, offsetBy: committedPrefixLength)
                        let delta = String(full[startIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !delta.isEmpty {
                            committedPrefixLength = full.count
                            segmentToEmit = delta
                            callback = segmentHandler
                        }
                    }
                    silenceFramesCount = 0
                }
            } else {
                silenceFramesCount = 0
            }
        }
        if let segmentToEmit, let callback {
            callback(segmentToEmit)
        }
    }

    public func finish() -> String {
        let activeReq: SFSpeechAudioBufferRecognitionRequest? = lock.withLock { request }
        activeReq?.endAudio()

        let alreadyFinal: Bool = lock.withLock { finishedFinal }
        if !alreadyFinal {
            _ = finishSema.wait(timeout: .now() + .milliseconds(420))
        }

        let remainder: String = lock.withLock {
            let full = latestTranscript
            guard full.count > committedPrefixLength else { return "" }
            let idx = full.index(full.startIndex, offsetBy: committedPrefixLength)
            return String(full[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        cancel()
        return remainder
    }

    public func cancel() {
        let (oldReq, oldTask): (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) = lock.withLock {
            let r = request
            let t = task
            request = nil
            task = nil
            segmentHandler = nil
            latestTranscript = ""
            committedPrefixLength = 0
            silenceFramesCount = 0
            return (r, t)
        }
        oldReq?.endAudio()
        oldTask?.cancel()
    }

    public func close() {
        cancel()
        recognizer = nil
        audioFormat = nil
    }
}

/// Composite factory that selects between `SherpaOnnxAsrEngine` (`SenseVoice` / `Whisper`)
/// and `AppleOnDeviceSpeechEngine` according to user settings and installed model packages.
public enum OfflineAsrResolver {
    public static func makeEngine(
        preference: VoiceEnginePreference,
        voiceStore: VoiceModelStore
    ) -> (engine: AsrEngineProvider, modelDirectory: URL?) {
        let activeModel = voiceStore.active()
        switch preference {
        case .sherpaOnly:
            return (SherpaOnnxAsrEngine(), activeModel?.directory)
        case .appleOnDeviceOnly:
            return (AppleOnDeviceSpeechEngine(), nil)
        case .autoPreferSenseVoice:
            if let activeModel, SherpaOnnxCRuntime.isAvailable {
                return (SherpaOnnxAsrEngine(), activeModel.directory)
            }
            return (AppleOnDeviceSpeechEngine(), nil)
        }
    }
}
