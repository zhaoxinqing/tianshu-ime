import CSherpaOnnx
import Darwin
import Foundation
import MigalaCoreKit

public enum AsrEngineError: LocalizedError, Equatable {
    case runtimeUnavailable(String)
    case modelMissing(String)
    case loadFailed(String)
    case onDeviceSpeechUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable(let m),
             .modelMissing(let m),
             .loadFailed(let m),
             .onDeviceSpeechUnavailable(let m):
            return m
        }
    }
}

/// Resolves `sherpa-onnx` v2.0.3 C-API functions at runtime from linked `sherpa-onnx.xcframework`
/// (or `libsherpa-onnx-c-api` on macOS). Uses exact compile-time C struct definitions from `CSherpaOnnx`.
public final class SherpaOnnxCRuntime: @unchecked Sendable {
    public static let shared: SherpaOnnxCRuntime? = SherpaOnnxCRuntime()

    typealias CreateRecognizerFn = @convention(c) (UnsafePointer<SherpaOnnxOfflineRecognizerConfig>?) -> OpaquePointer?
    typealias DestroyRecognizerFn = @convention(c) (OpaquePointer?) -> Void
    typealias CreateStreamFn = @convention(c) (OpaquePointer?) -> OpaquePointer?
    typealias DestroyStreamFn = @convention(c) (OpaquePointer?) -> Void
    typealias AcceptWaveformFn = @convention(c) (OpaquePointer?, Int32, UnsafePointer<Float>?, Int32) -> Void
    typealias DecodeStreamFn = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void
    typealias GetResultFn = @convention(c) (OpaquePointer?) -> UnsafePointer<SherpaOnnxOfflineRecognizerResult>?
    typealias DestroyResultFn = @convention(c) (UnsafePointer<SherpaOnnxOfflineRecognizerResult>?) -> Void

    typealias CreateVadFn = @convention(c) (UnsafePointer<SherpaOnnxVadModelConfig>?, Float) -> OpaquePointer?
    typealias DestroyVadFn = @convention(c) (OpaquePointer?) -> Void
    typealias VadAcceptFn = @convention(c) (OpaquePointer?, UnsafePointer<Float>?, Int32) -> Void
    typealias VadEmptyFn = @convention(c) (OpaquePointer?) -> Int32
    typealias VadDetectedFn = @convention(c) (OpaquePointer?) -> Int32
    typealias VadFrontFn = @convention(c) (OpaquePointer?) -> UnsafePointer<SherpaOnnxSpeechSegment>?
    typealias VadPopFn = @convention(c) (OpaquePointer?) -> Void
    typealias VadResetFn = @convention(c) (OpaquePointer?) -> Void
    typealias VadFlushFn = @convention(c) (OpaquePointer?) -> Void
    typealias DestroySegmentFn = @convention(c) (UnsafePointer<SherpaOnnxSpeechSegment>?) -> Void

    let createRecognizer: CreateRecognizerFn
    let destroyRecognizer: DestroyRecognizerFn
    let createStream: CreateStreamFn
    let destroyStream: DestroyStreamFn
    let acceptWaveform: AcceptWaveformFn
    let decodeStream: DecodeStreamFn
    let getResult: GetResultFn
    let destroyResult: DestroyResultFn

    let createVad: CreateVadFn
    let destroyVad: DestroyVadFn
    let vadAccept: VadAcceptFn
    let vadEmpty: VadEmptyFn
    let vadDetected: VadDetectedFn
    let vadFront: VadFrontFn
    let vadPop: VadPopFn
    let vadReset: VadResetFn
    let vadFlush: VadFlushFn
    let destroySegment: DestroySegmentFn

    private init?() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT on Apple Darwin
        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(rtldDefault, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }
        guard
            let cRec: CreateRecognizerFn = sym("SherpaOnnxCreateOfflineRecognizer"),
            let dRec: DestroyRecognizerFn = sym("SherpaOnnxDestroyOfflineRecognizer"),
            let cStr: CreateStreamFn = sym("SherpaOnnxCreateOfflineStream"),
            let dStr: DestroyStreamFn = sym("SherpaOnnxDestroyOfflineStream"),
            let acc: AcceptWaveformFn = sym("SherpaOnnxAcceptWaveformOffline"),
            let dec: DecodeStreamFn = sym("SherpaOnnxDecodeOfflineStream"),
            let getRes: GetResultFn = sym("SherpaOnnxGetOfflineStreamResult"),
            let dRes: DestroyResultFn = sym("SherpaOnnxDestroyOfflineRecognizerResult"),
            let cVad: CreateVadFn = sym("SherpaOnnxCreateVoiceActivityDetector"),
            let dVad: DestroyVadFn = sym("SherpaOnnxDestroyVoiceActivityDetector"),
            let vAcc: VadAcceptFn = sym("SherpaOnnxVoiceActivityDetectorAcceptWaveform"),
            let vEmp: VadEmptyFn = sym("SherpaOnnxVoiceActivityDetectorEmpty"),
            let vDet: VadDetectedFn = sym("SherpaOnnxVoiceActivityDetectorDetected"),
            let vFrt: VadFrontFn = sym("SherpaOnnxVoiceActivityDetectorFront"),
            let vPop: VadPopFn = sym("SherpaOnnxVoiceActivityDetectorPop"),
            let vRst: VadResetFn = sym("SherpaOnnxVoiceActivityDetectorReset"),
            let vFls: VadFlushFn = sym("SherpaOnnxVoiceActivityDetectorFlush"),
            let dSeg: DestroySegmentFn = sym("SherpaOnnxDestroySpeechSegment")
        else {
            return nil
        }
        self.createRecognizer = cRec
        self.destroyRecognizer = dRec
        self.createStream = cStr
        self.destroyStream = dStr
        self.acceptWaveform = acc
        self.decodeStream = dec
        self.getResult = getRes
        self.destroyResult = dRes
        self.createVad = cVad
        self.destroyVad = dVad
        self.vadAccept = vAcc
        self.vadEmpty = vEmp
        self.vadDetected = vDet
        self.vadFront = vFrt
        self.vadPop = vPop
        self.vadReset = vRst
        self.vadFlush = vFls
        self.destroySegment = dSeg
    }

    public static var isAvailable: Bool { shared != nil }
}

/// Offline `sherpa-onnx` ASR engine (`SenseVoice-Small int8` + `Silero VAD` + `Whisper`),
/// 100% parity with Android `SherpaEngine.kt`.
public final class SherpaOnnxAsrEngine: AsrEngineProvider {
    private static let pttMinFramePower: Double = 1.6e-5 // ~128 PCM16 RMS

    public private(set) var engineDisplayName: String = "SenseVoice 离线模型"

    private var recognizer: OpaquePointer?
    private var vad: OpaquePointer?
    private var mode: VoiceIpcMode = .dictation
    private var segmentHandler: ((String) -> Void)?

    private var pttHold: [Float] = []
    private var pttHeldCount = 0
    private var heardSpeech = false
    private var energyFrames = 0
    private var dictation: DictationSegments?

    public init() {}

    deinit {
        close()
    }

    public func load(modelDirectory: URL?) throws {
        close()
        guard let runtime = SherpaOnnxCRuntime.shared else {
            throw AsrEngineError.runtimeUnavailable("尚未链接 sherpa-onnx.xcframework（运行 scripts/fetch_sherpa_ios.sh 构建）")
        }
        guard let dir = modelDirectory else {
            throw AsrEngineError.modelMissing("尚未导入 SenseVoice 或 Whisper 离线语音模型 ZIP")
        }
        let family = try VoiceModelStore.detectFamily(in: dir)
        engineDisplayName = family == "SenseVoice" ? "SenseVoice-Small 离线" : "Whisper 离线"

        let tokensPath = dir.appendingPathComponent("tokens.txt").path
        let vadPath = dir.appendingPathComponent("silero_vad.onnx").path
        let senseModelPath = dir.appendingPathComponent("model.int8.onnx").path
        let whisperEncPath = dir.appendingPathComponent("encoder.int8.onnx").path
        let whisperDecPath = dir.appendingPathComponent("decoder.int8.onnx").path

        let openedRecognizer: OpaquePointer? = tokensPath.withCString { tokensCStr in
            "cpu".withCString { providerCStr in
                "greedy_search".withCString { decodingCStr in
                    var config = SherpaOnnxOfflineRecognizerConfig()
                    config.feat_config.sample_rate = Int32(MigalaVoiceSampleRate)
                    config.feat_config.feature_dim = 80
                    config.model_config.tokens = tokensCStr
                    config.model_config.num_threads = 2
                    config.model_config.provider = providerCStr
                    config.model_config.debug = 0
                    config.decoding_method = decodingCStr

                    if family == "SenseVoice" {
                        return senseModelPath.withCString { modelCStr in
                            "auto".withCString { langCStr in
                                config.model_config.sense_voice.model = modelCStr
                                config.model_config.sense_voice.language = langCStr
                                config.model_config.sense_voice.use_itn = 1
                                return runtime.createRecognizer(&config)
                            }
                        }
                    } else {
                        return whisperEncPath.withCString { encCStr in
                            whisperDecPath.withCString { decCStr in
                                "transcribe".withCString { taskCStr in
                                    config.model_config.whisper.encoder = encCStr
                                    config.model_config.whisper.decoder = decCStr
                                    config.model_config.whisper.task = taskCStr
                                    return runtime.createRecognizer(&config)
                                }
                            }
                        }
                    }
                }
            }
        }
        guard let openedRecognizer else {
            throw AsrEngineError.loadFailed("加载 \(family) ONNX 模型失败")
        }
        self.recognizer = openedRecognizer

        let openedVad: OpaquePointer? = vadPath.withCString { vadCStr in
            "cpu".withCString { providerCStr in
                var vadCfg = SherpaOnnxVadModelConfig()
                vadCfg.silero_vad.model = vadCStr
                vadCfg.silero_vad.threshold = 0.5
                vadCfg.silero_vad.min_silence_duration = 0.55
                vadCfg.silero_vad.min_speech_duration = 0.25
                vadCfg.silero_vad.window_size = Int32(MigalaSileroWindowShift)
                vadCfg.silero_vad.max_speech_duration = Float(MigalaDictationSegmentSeconds)
                vadCfg.sample_rate = Int32(MigalaVoiceSampleRate)
                vadCfg.num_threads = 1
                vadCfg.provider = providerCStr
                vadCfg.debug = 0
                return runtime.createVad(&vadCfg, 30.0)
            }
        }
        guard let openedVad else {
            close()
            throw AsrEngineError.loadFailed("加载 Silero VAD 模型失败")
        }
        self.vad = openedVad
    }

    public func selfTest() throws {
        guard let runtime = SherpaOnnxCRuntime.shared, let vad else {
            throw AsrEngineError.runtimeUnavailable("语音引擎未就绪")
        }
        let silence = [Float](repeating: 0, count: MigalaVoiceSampleRate)
        _ = decodeSamples(silence)
        silence.withUnsafeBufferPointer { buf in
            runtime.vadAccept(vad, buf.baseAddress, Int32(buf.count))
        }
        runtime.vadFlush(vad)
        runtime.vadReset(vad)
    }

    public func start(mode: VoiceIpcMode, onSegment: @escaping (String) -> Void) throws {
        guard recognizer != nil, let vad, let runtime = SherpaOnnxCRuntime.shared else {
            throw AsrEngineError.loadFailed("离线识别器未初始化")
        }
        cancel()
        self.mode = mode
        self.segmentHandler = onSegment
        if mode == .pushToTalk {
            self.pttHold = [Float](repeating: 0, count: MigalaVoiceSampleRate * MigalaMaxUtteranceSeconds)
        } else {
            let detector = SherpaVadDetector(vad: vad, runtime: runtime)
            self.dictation = DictationSegments(detector: detector) { [weak self] segSamples in
                guard let self else { return }
                let text = self.decodeSamples(segSamples)
                if !text.isEmpty {
                    self.segmentHandler?(text)
                }
            }
        }
    }

    public func append(samples: [Int16]) {
        guard segmentHandler != nil, let runtime = SherpaOnnxCRuntime.shared, let vad else { return }
        if mode == .pushToTalk {
            let count = min(samples.count, pttHold.count - pttHeldCount)
            guard count > 0 else { return }
            var scratch = [Float](repeating: 0, count: count)
            var sumSq = 0.0
            for i in 0..<count {
                let s = Float(samples[i]) / 32768.0
                pttHold[pttHeldCount + i] = s
                scratch[i] = s
                sumSq += Double(s * s)
            }
            if (sumSq / Double(count)) >= Self.pttMinFramePower {
                energyFrames += 1
            }
            scratch.withUnsafeBufferPointer { buf in
                runtime.vadAccept(vad, buf.baseAddress, Int32(buf.count))
            }
            while runtime.vadEmpty(vad) == 0 {
                heardSpeech = true
                if let seg = runtime.vadFront(vad) {
                    runtime.destroySegment(seg)
                }
                runtime.vadPop(vad)
            }
            pttHeldCount += count
        } else {
            dictation?.append(samples)
        }
    }

    public func finish() -> String {
        defer { cancel() }
        guard let runtime = SherpaOnnxCRuntime.shared, let vad else { return "" }
        if mode == .pushToTalk {
            guard pttHeldCount > 0 else { return "" }
            let slice = Array(pttHold[0..<pttHeldCount])
            runtime.vadFlush(vad)
            let hasVad = heardSpeech || (runtime.vadEmpty(vad) == 0)
            if hasVad || energyFrames >= 2 {
                return decodeSamples(slice)
            }
            return ""
        } else {
            dictation?.finish()
            return ""
        }
    }

    public func cancel() {
        segmentHandler = nil
        pttHold = []
        pttHeldCount = 0
        heardSpeech = false
        energyFrames = 0
        dictation?.clear()
        dictation = nil
        if let vad, let runtime = SherpaOnnxCRuntime.shared {
            runtime.vadReset(vad)
        }
    }

    public func close() {
        cancel()
        if let runtime = SherpaOnnxCRuntime.shared {
            if let vad {
                runtime.destroyVad(vad)
                self.vad = nil
            }
            if let recognizer {
                runtime.destroyRecognizer(recognizer)
                self.recognizer = nil
            }
        }
    }

    private func decodeSamples(_ samples: [Float]) -> String {
        guard !samples.isEmpty,
              let runtime = SherpaOnnxCRuntime.shared,
              let recognizer,
              let stream = runtime.createStream(recognizer) else {
            return ""
        }
        defer { runtime.destroyStream(stream) }
        samples.withUnsafeBufferPointer { buf in
            runtime.acceptWaveform(stream, Int32(MigalaVoiceSampleRate), buf.baseAddress, Int32(buf.count))
        }
        runtime.decodeStream(recognizer, stream)
        guard let resPtr = runtime.getResult(stream) else { return "" }
        defer { runtime.destroyResult(resPtr) }
        guard let cText = resPtr.pointee.text else { return "" }
        return String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class SherpaVadDetector: VadSpeechDetector {
        private let vad: OpaquePointer
        private let runtime: SherpaOnnxCRuntime

        init(vad: OpaquePointer, runtime: SherpaOnnxCRuntime) {
            self.vad = vad
            self.runtime = runtime
        }

        func acceptWaveform(_ samples: [Float]) {
            samples.withUnsafeBufferPointer { buf in
                runtime.vadAccept(vad, buf.baseAddress, Int32(buf.count))
            }
        }

        func isSpeechDetected() -> Bool {
            runtime.vadDetected(vad) != 0
        }

        func flush() {
            runtime.vadFlush(vad)
        }

        func poll() -> (start: Int64, length: Int)? {
            guard runtime.vadEmpty(vad) == 0,
                  let segPtr = runtime.vadFront(vad) else {
                return nil
            }
            let start = segPtr.pointee.start
            let n = Int(segPtr.pointee.n)
            runtime.destroySegment(segPtr)
            runtime.vadPop(vad)
            return (start, n)
        }
    }
}
