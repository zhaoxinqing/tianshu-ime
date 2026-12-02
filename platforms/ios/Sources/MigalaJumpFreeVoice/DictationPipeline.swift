import Foundation
import MigalaCoreKit

public let MigalaVoiceSampleRate = 16_000
public let MigalaMaxUtteranceSeconds = 25
public let MigalaDictationSegmentSeconds = 20
public let MigalaSileroWindowShift = 512

public protocol AsrEngineProvider: AnyObject {
    var engineDisplayName: String { get }
    func load(modelDirectory: URL?) throws
    func selfTest() throws
    func start(mode: VoiceIpcMode, onSegment: @escaping (String) -> Void) throws
    func append(samples: [Int16])
    func finish() -> String
    func cancel()
    func close()
}

/// 16 kHz PCM16 ring buffer with 1.2s pre-roll and 20s speech-duration tracker (100% parity with Android `DictationPcm`).
public final class DictationPcm {
    private let rate: Int
    private let preRoll: Int
    private var ring: [Int16]
    public private(set) var end: Int64 = 0
    private var decodedThrough: Int64 = 0
    private var speechObservedAt: Int64?

    public init(rate: Int = MigalaVoiceSampleRate) {
        self.rate = rate
        self.preRoll = rate * 6 / 5 // 1.2 seconds including Silero onset latency
        self.ring = [Int16](repeating: 0, count: rate * (MigalaMaxUtteranceSeconds + 5))
    }

    public func append(_ samples: [Int16]) {
        let cap = Int64(ring.count)
        for sample in samples {
            ring[Int(end % cap)] = sample
            end += 1
        }
    }

    public func observeSpeech(active: Bool) -> Bool {
        guard active else {
            speechObservedAt = nil
            return false
        }
        let onset: Int64
        if let existing = speechObservedAt {
            onset = existing
        } else {
            speechObservedAt = end
            onset = end
        }
        return (end - onset) >= Int64(rate * MigalaDictationSegmentSeconds)
    }

    public func take(start: Int64, length: Int) -> [Float] {
        guard length > 0 else { return [] }
        let segmentEnd = min(start + Int64(length), end)
        let earliest = max(decodedThrough, end - Int64(ring.count))
        let first = max(earliest, start - Int64(preRoll))
        guard segmentEnd > first else { return [] }
        decodedThrough = segmentEnd

        let count = Int(segmentEnd - first)
        let cap = Int64(ring.count)
        var out = [Float](repeating: 0, count: count)
        var hasNonZero = false
        for idx in 0..<count {
            let v = Float(ring[Int((first + Int64(idx)) % cap)]) / 32768.0
            out[idx] = v
            if v != 0 { hasNonZero = true }
        }
        return hasNonZero ? out : []
    }

    public func restartSpeechClock() {
        speechObservedAt = nil
    }

    public func clear() {
        for i in ring.indices { ring[i] = 0 }
        end = 0
        decodedThrough = 0
        speechObservedAt = nil
    }
}

public protocol VadSpeechDetector: AnyObject {
    func acceptWaveform(_ samples: [Float])
    func isSpeechDetected() -> Bool
    func flush()
    func poll() -> (start: Int64, length: Int)?
}

/// Continuous VAD dictation segmenter with 20s forced split & AC/slope/curvature continuation speech filter
/// (100% parity with Android `DictationSegments`).
public final class DictationSegments {
    private static let sileroMaxWindow = MigalaSileroWindowShift + 64
    private static let continuationWindow = MigalaVoiceSampleRate / 100 // 10 ms
    private static let minContinuationPower = 1.0 / (1024.0 * 1024.0)   // ~32 PCM16 RMS
    private static let minSlopePowerRatio = 0.07 * 0.07
    private static let maxCurvaturePowerRatio = 1.6 * 1.6

    private let detector: VadSpeechDetector
    private let recognize: ([Float]) -> Void
    private let pcm: DictationPcm
    private var forcedAt: Int64?

    public init(
        detector: VadSpeechDetector,
        pcm: DictationPcm = DictationPcm(),
        recognize: @escaping ([Float]) -> Void
    ) {
        self.detector = detector
        self.pcm = pcm
        self.recognize = recognize
    }

    public func append(_ samples: [Int16]) {
        pcm.append(samples)
        let floats = samples.map { Float($0) / 32768.0 }
        detector.acceptWaveform(floats)
        drain()
        if pcm.observeSpeech(active: detector.isSpeechDetected()) {
            detector.flush()
            drain()
            forcedAt = pcm.end
            pcm.restartSpeechClock()
        }
    }

    public func finish() {
        detector.flush()
        drain()
        guard let cut = forcedAt else { return }
        let remaining = pcm.end - cut
        if remaining >= 1 && remaining < Int64(Self.sileroMaxWindow) {
            deliver(start: cut, length: Int(remaining))
        }
    }

    public func clear() {
        forcedAt = nil
        pcm.clear()
    }

    private func drain() {
        while let seg = detector.poll() {
            deliver(start: seg.start, length: seg.length)
        }
    }

    private func deliver(start: Int64, length: Int) {
        let samples = pcm.take(start: start, length: length)
        guard !samples.isEmpty else { return }
        if start == forcedAt && !Self.hasContinuationSpeech(samples) {
            return
        }
        recognize(samples)
    }

    public static func hasContinuationSpeech(_ samples: [Float]) -> Bool {
        let win = continuationWindow
        guard samples.count >= win else { return false }
        var previousWindowQualified = false
        var start = 0
        while start <= samples.count - win {
            var sum = 0.0
            var power = 0.0
            var diffPower = 0.0
            var secondDiffPower = 0.0
            var prev = Double(samples[start])
            var prevDiff = 0.0

            for idx in start..<(start + win) {
                let sample = Double(samples[idx])
                sum += sample
                power += sample * sample
                let diff = sample - prev
                if idx > start {
                    diffPower += diff * diff
                }
                if idx > start + 1 {
                    let secondDiff = diff - prevDiff
                    secondDiffPower += secondDiff * secondDiff
                }
                prev = sample
                prevDiff = diff
            }

            let acPower = (power - (sum * sum) / Double(win)) / Double(win)
            let slopePower = diffPower / Double(win - 1)
            let curvaturePower = secondDiffPower / Double(win - 2)

            let qualifies = acPower >= minContinuationPower
                && slopePower >= acPower * minSlopePowerRatio
                && curvaturePower <= slopePower * maxCurvaturePowerRatio

            if qualifies && previousWindowQualified {
                return true
            }
            previousWindowQualified = qualifies
            start += win
        }
        return false
    }
}

/// Producer-consumer voice recognition session with 15-second (300 × 50ms frames) cold-start queue
/// so zero opening words are swallowed while ONNX/ANE models load, plus configurable idle unload.
public final class VoiceSession: @unchecked Sendable {
    public enum EndReason: Equatable, Sendable {
        case finished
        case failed(String)
        case overflow
    }

    public final class Run: @unchecked Sendable {
        private enum RunState {
            case running, finishRequested, cancelled, failed(String), overflow
        }

        private let lock = NSLock()
        private let modeSema = DispatchSemaphore(value: 0)
        private var chosenMode: VoiceIpcMode?
        private var modeSignaled = false
        private var state: RunState = .running
        private var audioQueue: [[Int16]] = []
        private let maxFrames = 300 // 15s of 800-sample (50ms) frames
        private var frameWake = DispatchSemaphore(value: 0)
        private(set) var capturing = true

        public let modelDirectory: URL?
        public let onSegment: @Sendable (String) -> Void
        public let onLevel: @Sendable (Int) -> Void
        public let onEnded: @Sendable (EndReason) -> Void

        init(
            initialMode: VoiceIpcMode?,
            modelDirectory: URL?,
            onSegment: @escaping @Sendable (String) -> Void,
            onLevel: @escaping @Sendable (Int) -> Void,
            onEnded: @escaping @Sendable (EndReason) -> Void
        ) {
            self.chosenMode = initialMode
            if initialMode != nil {
                self.modeSignaled = true
            }
            self.modelDirectory = modelDirectory
            self.onSegment = onSegment
            self.onLevel = onLevel
            self.onEnded = onEnded
        }

        public var currentMode: VoiceIpcMode? {
            lock.withLock { chosenMode }
        }

        public func choose(_ mode: VoiceIpcMode) {
            let signal: Bool = lock.withLock {
                chosenMode = mode
                if !modeSignaled {
                    modeSignaled = true
                    return true
                }
                return false
            }
            if signal { modeSema.signal() }
        }

        func awaitMode(timeoutSeconds: TimeInterval = 5.0) -> VoiceIpcMode? {
            let existing: VoiceIpcMode? = lock.withLock { chosenMode }
            if let existing { return existing }
            _ = modeSema.wait(timeout: .now() + timeoutSeconds)
            return lock.withLock { chosenMode }
        }

        public func pushAudioFrame(_ frame: [Int16]) -> Bool {
            guard !frame.isEmpty else { return true }
            let outcome: (accepted: Bool, peak: Int) = lock.withLock {
                switch state {
                case .running:
                    if audioQueue.count >= maxFrames {
                        state = .overflow
                        capturing = false
                        return (false, 0)
                    }
                    audioQueue.append(frame)
                    var peak = 0
                    for s in frame {
                        let a = abs(Int(s))
                        if a > peak { peak = a }
                    }
                    return (true, peak)
                default:
                    return (false, 0)
                }
            }
            if outcome.accepted {
                onLevel(outcome.peak)
                frameWake.signal()
            } else {
                frameWake.signal()
            }
            return outcome.accepted
        }

        public func finishCapture() {
            lock.withLock {
                if case .running = state {
                    state = .finishRequested
                }
                capturing = false
            }
            frameWake.signal()
        }

        public func cancel() {
            let signalMode: Bool = lock.withLock {
                state = .cancelled
                capturing = false
                audioQueue.removeAll()
                if !modeSignaled {
                    modeSignaled = true
                    return true
                }
                return false
            }
            if signalMode { modeSema.signal() }
            frameWake.signal()
        }

        func fail(_ msg: String) {
            let signalMode: Bool = lock.withLock {
                state = .failed(msg)
                capturing = false
                if !modeSignaled {
                    modeSignaled = true
                    return true
                }
                return false
            }
            if signalMode { modeSema.signal() }
            frameWake.signal()
        }

        func isAccepting() -> Bool {
            lock.withLock {
                switch state {
                case .running, .finishRequested: return true
                default: return false
                }
            }
        }

        func isFinishRequested() -> Bool {
            lock.withLock {
                if case .finishRequested = state { return true }
                return false
            }
        }

        func isCancelled() -> Bool {
            lock.withLock {
                if case .cancelled = state { return true }
                return false
            }
        }

        func hasPendingWork() -> Bool {
            lock.withLock { capturing || !audioQueue.isEmpty }
        }

        func popFrame(timeoutMs: Int = 40) -> [Int16]? {
            if let immediate: [Int16] = lock.withLock({ audioQueue.isEmpty ? nil : audioQueue.removeFirst() }) {
                return immediate
            }
            _ = frameWake.wait(timeout: .now() + .milliseconds(timeoutMs))
            return lock.withLock { audioQueue.isEmpty ? nil : audioQueue.removeFirst() }
        }

        func endReason() -> EndReason {
            lock.withLock {
                switch state {
                case .overflow: return .overflow
                case .failed(let m): return .failed(m)
                default: return .finished
                }
            }
        }
    }

    private let engineFactory: () -> AsrEngineProvider
    private let idleSeconds: TimeInterval
    private let inferenceQueue = DispatchQueue(label: "org.zacard.migalaime.asr-inference", qos: .userInitiated)
    private let lock = NSLock()

    private var currentRun: Run?
    private var generation: UInt64 = 0
    private var closed = false
    private var engine: AsrEngineProvider?
    private var loadedModelKey: String?
    private var idleWorkItem: DispatchWorkItem?

    public init(engineFactory: @escaping () -> AsrEngineProvider, idleSeconds: TimeInterval = 180) {
        self.engineFactory = engineFactory
        self.idleSeconds = idleSeconds
    }

    deinit {
        close()
    }

    public var loadedEngineName: String? {
        lock.withLock { engine?.engineDisplayName }
    }

    @discardableResult
    public func start(
        mode: VoiceIpcMode?,
        modelDirectory: URL?,
        onSegment: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (Int) -> Void,
        onEnded: @escaping @Sendable (EndReason) -> Void
    ) -> Run {
        let (run, token): (Run, UInt64) = lock.withLock {
            currentRun?.cancel()
            generation &+= 1
            let r = Run(initialMode: mode, modelDirectory: modelDirectory, onSegment: onSegment, onLevel: onLevel, onEnded: onEnded)
            currentRun = r
            idleWorkItem?.cancel()
            idleWorkItem = nil
            return (r, generation)
        }

        inferenceQueue.async { [weak self] in
            self?.inferOnQueue(run: run, token: token)
        }
        return run
    }

    public func trimMemory() {
        let token: UInt64? = lock.withLock {
            if closed || currentRun != nil { return nil }
            idleWorkItem?.cancel()
            idleWorkItem = nil
            return generation
        }
        guard let token else { return }
        inferenceQueue.async { [weak self] in
            guard let self else { return }
            let shouldUnload = self.lock.withLock { self.generation == token && self.currentRun == nil }
            if shouldUnload {
                self.unloadOnQueue()
            }
        }
    }

    public func close() {
        let shouldClose: Bool = lock.withLock {
            if closed { return false }
            closed = true
            generation &+= 1
            currentRun?.cancel()
            currentRun = nil
            idleWorkItem?.cancel()
            idleWorkItem = nil
            return true
        }
        guard shouldClose else { return }
        inferenceQueue.sync {
            unloadOnQueue()
        }
    }

    private func inferOnQueue(run: Run, token: UInt64) {
        var failureMessage: String?
        do {
            guard run.isAccepting() else { return }
            let targetKey = run.modelDirectory?.path ?? "__builtin__"
            if loadedModelKey != targetKey || engine == nil {
                unloadOnQueue()
                let created = engineFactory()
                try created.load(modelDirectory: run.modelDirectory)
                lock.withLock {
                    engine = created
                    loadedModelKey = targetKey
                }
            }
            guard run.isAccepting(), let activeEngine = lock.withLock({ engine }) else { return }
            guard let resolvedMode = run.awaitMode() else {
                run.fail("语音模式等待超时")
                failureMessage = "语音模式等待超时"
                return
            }
            guard run.isAccepting() else { return }

            try activeEngine.start(mode: resolvedMode) { text in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if run.isAccepting() && !trimmed.isEmpty {
                    run.onSegment(trimmed)
                }
            }

            while run.isAccepting() && run.hasPendingWork() {
                if let frame = run.popFrame(timeoutMs: 40), run.isAccepting() {
                    activeEngine.append(samples: frame)
                }
            }

            if run.isFinishRequested() {
                let tail = activeEngine.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    run.onSegment(tail)
                }
            }
        } catch {
            let msg = error.localizedDescription
            run.fail(msg)
            failureMessage = msg
            unloadOnQueue()
        }

        if let activeEngine = lock.withLock({ engine }) {
            activeEngine.cancel()
        }
        if !run.isCancelled() {
            if let failureMessage {
                run.onEnded(.failed(failureMessage))
            } else {
                run.onEnded(run.endReason())
            }
        }
        scheduleIdleUnload(token: token)
    }

    private func scheduleIdleUnload(token: UInt64) {
        lock.withLock {
            guard !closed, generation == token else { return }
            currentRun = nil
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let canUnload = self.lock.withLock { !self.closed && self.generation == token && self.currentRun == nil }
                if canUnload {
                    self.unloadOnQueue()
                }
            }
            idleWorkItem = item
            inferenceQueue.asyncAfter(deadline: .now() + idleSeconds, execute: item)
        }
    }

    private func unloadOnQueue() {
        let old: AsrEngineProvider? = lock.withLock {
            let e = engine
            engine = nil
            loadedModelKey = nil
            return e
        }
        old?.close()
    }
}
