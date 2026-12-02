import AVFoundation
import Foundation
import MigalaCoreKit

public protocol PcmCaptureSource: AnyObject {
    func start(onFrame: @escaping @Sendable ([Int16]) -> Void) throws
    func stop()
}

public protocol VoiceLiveActivityManaging: AnyObject, Sendable {
    func startOrUpdate(phase: VoiceDaemonPhase, engineName: String, statusText: String)
    func endAll()
}

/// Production `AVAudioEngine` 16 kHz mono Int16 capture source with iOS background audio session support.
public final class AVAudioEngineCaptureSource: PcmCaptureSource {
    private let audioEngine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var running = false
    private var sampleResidual: [Int16] = []
    private let residualLock = NSLock()
    private let targetFrameSamples = 800 // 50 ms @ 16 kHz

    public init() {}

    public func start(onFrame: @escaping @Sendable ([Int16]) -> Void) throws {
        if running { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
        )
        try session.setActive(true, options: [])
        #endif

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AsrEngineError.loadFailed("麦克风硬件输入不可用或权限未授予")
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(MigalaVoiceSampleRate),
            channels: 1,
            interleaved: true
        ), let conv = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw AsrEngineError.loadFailed("无法初始化 16kHz 音频重采样器")
        }
        self.converter = conv
        residualLock.withLock { sampleResidual.removeAll(keepingCapacity: true) }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter else { return }
            let ratio = Double(MigalaVoiceSampleRate) / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var provided = false
            var convError: NSError?
            let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, convError == nil, outBuf.frameLength > 0,
                  let ch0 = outBuf.int16ChannelData?[0] else {
                return
            }

            let count = Int(outBuf.frameLength)
            let incoming = Array(UnsafeBufferPointer(start: ch0, count: count))
            var framesToEmit: [[Int16]] = []
            self.residualLock.withLock {
                self.sampleResidual.append(contentsOf: incoming)
                while self.sampleResidual.count >= self.targetFrameSamples {
                    let chunk = Array(self.sampleResidual.prefix(self.targetFrameSamples))
                    self.sampleResidual.removeFirst(self.targetFrameSamples)
                    framesToEmit.append(chunk)
                }
            }
            for chunk in framesToEmit {
                onFrame(chunk)
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        running = true
    }

    public func stop() {
        guard running else { return }
        running = false
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        converter = nil
        residualLock.withLock { sampleResidual.removeAll() }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// HostApp background/foreground daemon powering Jump-Free Speech Recognition (`不跳转语音识别`).
/// Coordinates:
/// 1. Warm `AVAudioSession` standby with strict O(1) privacy frame discard when idle
/// 2. Instant `< 5 ms` Darwin Notification command execution from `KeyboardExtension`
/// 3. Cold background wakeup via iOS 18 `AudioRecordingIntent` + `LiveActivity`
/// 4. Dual offline ASR (`SenseVoice-Small int8` / `Whisper` via `sherpa-onnx` + `AppleOnDeviceSpeechEngine`)
public final class JumpFreeVoiceDaemon: @unchecked Sendable {
    public static var shared: JumpFreeVoiceDaemon?

    private let container: AppGroupContainer
    private let preferences: ImePreferences
    private let voiceStore: VoiceModelStore
    public let ipc: VoiceIpcBus
    private let captureFactory: () -> PcmCaptureSource
    private let customEngineFactory: (() -> (engine: AsrEngineProvider, modelDirectory: URL?))?
    private let liveActivity: VoiceLiveActivityManaging?

    private let queue = DispatchQueue(label: "org.zacard.migalaime.voice-daemon", qos: .userInteractive)
    private var captureSource: PcmCaptureSource?
    private var voiceSession: VoiceSession?
    private var activeRun: VoiceSession.Run?
    private var activeSessionId: String?
    private var lastHandledCmdSeq: UInt64 = 0
    private var currentPhase: VoiceDaemonPhase = .cold
    private var currentMode: VoiceIpcMode?
    private var activeEngineLabel: String = "本地离线语音"
    private var standbyExpiresEpoch: TimeInterval?

    private var heartbeatTimer: DispatchSourceTimer?
    private var standbyTimer: DispatchSourceTimer?
    private var cmdObserverToken: UUID?
    private var modelObserverToken: UUID?
    private var lastLevelPublishNanos: UInt64 = 0

    // Atomic-locked O(1) audio gate: when false (`standby`), microphone callback drops frames immediately!
    private let gateLock = NSLock()
    private var gateOpenRun: VoiceSession.Run?

    public init(
        container: AppGroupContainer,
        preferences: ImePreferences,
        voiceStore: VoiceModelStore,
        ipc: VoiceIpcBus? = nil,
        captureFactory: @escaping () -> PcmCaptureSource = { AVAudioEngineCaptureSource() },
        customEngineFactory: (() -> (engine: AsrEngineProvider, modelDirectory: URL?))? = nil,
        liveActivity: VoiceLiveActivityManaging? = nil
    ) {
        self.container = container
        self.preferences = preferences
        self.voiceStore = voiceStore
        self.ipc = ipc ?? VoiceIpcBus(container: container)
        self.captureFactory = captureFactory
        self.customEngineFactory = customEngineFactory
        self.liveActivity = liveActivity

        self.lastHandledCmdSeq = self.ipc.readCommand()?.seq ?? 0
        self.cmdObserverToken = DarwinNotifier.shared.observe(DarwinNotifier.voiceCommand) { [weak self] in
            self?.processPendingCommand()
        }
        self.modelObserverToken = DarwinNotifier.shared.observe(DarwinNotifier.voiceModelChanged) { [weak self] in
            self?.queue.async {
                self?.voiceSession?.trimMemory()
                self?.voiceSession = nil
            }
        }
    }

    deinit {
        if let t = cmdObserverToken {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceCommand, token: t)
        }
        if let m = modelObserverToken {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceModelChanged, token: m)
        }
        shutdownSync()
    }

    /// Starts warm background standby (`免跳转语音热待命`) from HostApp UI, URL scheme, or Shortcut.
    public func activateStandby(completion: (@Sendable (Result<Void, Error>) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.ensureWarmCaptureOnQueue()
                self.enterStandbyOnQueue()
                completion?(.success(()))
            } catch {
                self.transitionErrorOnQueue(message: error.localizedDescription)
                completion?(.failure(error))
            }
        }
    }

    /// Invoked directly by iOS 18 `StartVoiceDictationIntent.perform()` in `HostApp` background process!
    public func startRecordingFromIntent(mode: VoiceIpcMode, sessionId: String) throws {
        var caughtError: Error?
        queue.sync {
            do {
                try ensureWarmCaptureOnQueue()
                beginRecordingOnQueue(sessionId: sessionId, initialMode: mode)
            } catch {
                transitionErrorOnQueue(message: error.localizedDescription)
                caughtError = error
            }
        }
        if let caughtError {
            throw caughtError
        }
    }

    public func stopAll() {
        queue.async { [weak self] in
            self?.shutdownOnQueue()
        }
    }

    public func shutdownSync() {
        queue.sync {
            shutdownOnQueue()
        }
    }

    public func processPendingCommand() {
        queue.async { [weak self] in
            guard let self, let cmd = self.ipc.readCommand() else { return }
            guard cmd.seq > self.lastHandledCmdSeq else { return }
            self.lastHandledCmdSeq = cmd.seq
            self.handleCommandOnQueue(cmd)
        }
    }

    // MARK: - Internal Queue State Machine

    private func handleCommandOnQueue(_ cmd: VoiceIpcCommand) {
        switch cmd.kind {
        case .ping:
            publishDaemonStateOnQueue(rmsLevel: 0)

        case .enterStandby:
            do {
                try ensureWarmCaptureOnQueue()
                enterStandbyOnQueue()
            } catch {
                transitionErrorOnQueue(message: error.localizedDescription)
            }

        case .stopStandby:
            shutdownOnQueue()

        case .startUncertain:
            do {
                try ensureWarmCaptureOnQueue()
                beginRecordingOnQueue(sessionId: cmd.sessionId, initialMode: nil)
            } catch {
                transitionErrorOnQueue(message: error.localizedDescription)
            }

        case .startDictation:
            do {
                try ensureWarmCaptureOnQueue()
                beginRecordingOnQueue(sessionId: cmd.sessionId, initialMode: .dictation)
            } catch {
                transitionErrorOnQueue(message: error.localizedDescription)
            }

        case .startPushToTalk:
            do {
                try ensureWarmCaptureOnQueue()
                beginRecordingOnQueue(sessionId: cmd.sessionId, initialMode: .pushToTalk)
            } catch {
                transitionErrorOnQueue(message: error.localizedDescription)
            }

        case .chooseDictation:
            guard let run = activeRun else { return }
            currentMode = .dictation
            currentPhase = .listening
            run.choose(.dictation)
            publishDaemonStateOnQueue(rmsLevel: 0, statusOverride: "正在聆听…")
            liveActivity?.startOrUpdate(phase: .listening, engineName: activeEngineLabel, statusText: "正在聆听 · 离线不联网")

        case .choosePushToTalk:
            guard let run = activeRun else { return }
            currentMode = .pushToTalk
            currentPhase = .holding
            run.choose(.pushToTalk)
            publishDaemonStateOnQueue(rmsLevel: 0, statusOverride: "松开立即上屏")
            liveActivity?.startOrUpdate(phase: .holding, engineName: activeEngineLabel, statusText: "按住说话 · 松手即上屏")

        case .finish:
            guard let run = activeRun else { return }
            gateLock.withLock { gateOpenRun = nil }
            currentPhase = .processing
            publishDaemonStateOnQueue(rmsLevel: 0, statusOverride: "正在识别…")
            liveActivity?.startOrUpdate(phase: .processing, engineName: activeEngineLabel, statusText: "正在本地转写…")
            run.finishCapture()

        case .cancel:
            activeRun?.cancel()
            activeRun = nil
            gateLock.withLock { gateOpenRun = nil }
            enterStandbyOrShutdownAfterSessionOnQueue()
        }
    }

    private func ensureWarmCaptureOnQueue() throws {
        if let captureSource {
            _ = captureSource
            startHeartbeatTimerOnQueue()
            return
        }
        let source = captureFactory()
        try source.start { [weak self] pcmFrame in
            guard let self else { return }
            // STRICT PRIVACY STANDBY GATE: Drop frame in O(1) when not actively recording!
            guard let targetRun = self.gateLock.withLock({ self.gateOpenRun }) else {
                return
            }
            _ = targetRun.pushAudioFrame(pcmFrame)
        }
        self.captureSource = source
        startHeartbeatTimerOnQueue()
    }

    private func beginRecordingOnQueue(sessionId: String, initialMode: VoiceIpcMode?) {
        standbyTimer?.cancel()
        standbyTimer = nil
        standbyExpiresEpoch = nil

        activeRun?.cancel()
        activeSessionId = sessionId
        currentMode = initialMode
        currentPhase = initialMode == nil ? .preparing : (initialMode == .pushToTalk ? .holding : .listening)

        let settings = preferences.settings()
        let resolved: (engine: AsrEngineProvider, modelDirectory: URL?)
        if let customEngineFactory {
            resolved = customEngineFactory()
        } else {
            resolved = OfflineAsrResolver.makeEngine(preference: settings.voiceEnginePreference, voiceStore: voiceStore)
        }
        activeEngineLabel = resolved.engine.engineDisplayName

        if voiceSession == nil {
            voiceSession = VoiceSession(
                engineFactory: { [customEngineFactory, preferences, voiceStore] in
                    if let customEngineFactory {
                        return customEngineFactory().engine
                    }
                    return OfflineAsrResolver.makeEngine(
                        preference: preferences.settings().voiceEnginePreference,
                        voiceStore: voiceStore
                    ).engine
                },
                idleSeconds: 180
            )
        }

        let statusLabel: String
        switch initialMode {
        case .dictation: statusLabel = "正在聆听…"
        case .pushToTalk: statusLabel = "松开立即上屏"
        case nil: statusLabel = "语音准备中…"
        }
        publishDaemonStateOnQueue(rmsLevel: 0, statusOverride: statusLabel)
        liveActivity?.startOrUpdate(phase: currentPhase, engineName: activeEngineLabel, statusText: statusLabel)

        let capturedSessionId = sessionId
        let run = voiceSession!.start(
            mode: initialMode,
            modelDirectory: resolved.modelDirectory,
            onSegment: { [weak self] text in
                guard let self else { return }
                self.queue.async {
                    let mode = self.currentMode ?? .dictation
                    _ = self.ipc.publishSegment(sessionId: capturedSessionId, mode: mode, text: text)
                }
            },
            onLevel: { [weak self] peak in
                guard let self else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                // Throttle IPC level updates to ~15 Hz (65 ms) for smooth 13-bar waveform with minimal I/O
                guard now - self.lastLevelPublishNanos >= 65_000_000 else { return }
                self.lastLevelPublishNanos = now
                self.queue.async {
                    guard self.activeSessionId == capturedSessionId,
                          (self.currentPhase == .listening || self.currentPhase == .holding || self.currentPhase == .preparing) else {
                        return
                    }
                    if self.currentPhase == .preparing, let m = self.currentMode {
                        self.currentPhase = m == .pushToTalk ? .holding : .listening
                    }
                    self.publishDaemonStateOnQueue(rmsLevel: peak)
                }
            },
            onEnded: { [weak self] reason in
                guard let self else { return }
                self.queue.async {
                    guard self.activeSessionId == capturedSessionId else { return }
                    self.gateLock.withLock { self.gateOpenRun = nil }
                    self.activeRun = nil
                    switch reason {
                    case .finished:
                        self.enterStandbyOrShutdownAfterSessionOnQueue()
                    case .overflow:
                        self.transitionErrorOnQueue(message: "单次录音超出缓冲区上限，已自动停止", keepCaptureStandby: true)
                    case .failed(let msg):
                        self.transitionErrorOnQueue(message: msg, keepCaptureStandby: true)
                    }
                }
            }
        )

        self.activeRun = run
        self.gateLock.withLock { self.gateOpenRun = run }
    }

    private func enterStandbyOrShutdownAfterSessionOnQueue() {
        let policy = preferences.settings().voiceStandbyPolicy
        if policy == .onDemandOnly {
            shutdownOnQueue()
        } else {
            enterStandbyOnQueue()
        }
    }

    private func enterStandbyOnQueue() {
        gateLock.withLock { gateOpenRun = nil }
        activeRun = nil
        currentMode = nil
        currentPhase = .standby

        let policy = preferences.settings().voiceStandbyPolicy
        standbyTimer?.cancel()
        standbyTimer = nil

        if let idleSec = policy.idleSeconds {
            let exp = Date().timeIntervalSince1970 + idleSec
            standbyExpiresEpoch = exp
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + idleSec)
            timer.setEventHandler { [weak self] in
                guard let self, self.currentPhase == .standby else { return }
                self.shutdownOnQueue()
            }
            timer.resume()
            standbyTimer = timer
        } else {
            standbyExpiresEpoch = nil
        }

        publishDaemonStateOnQueue(rmsLevel: 0, statusOverride: "免跳转热待命中")
        liveActivity?.startOrUpdate(
            phase: .standby,
            engineName: activeEngineLabel,
            statusText: "天枢免跳转语音待命中 · 静音零采音"
        )
    }

    private func transitionErrorOnQueue(message: String, keepCaptureStandby: Bool = false) {
        gateLock.withLock { gateOpenRun = nil }
        activeRun = nil
        if !keepCaptureStandby {
            captureSource?.stop()
            captureSource = nil
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
        }
        currentPhase = .error
        let now = Date().timeIntervalSince1970
        ipc.publishState(VoiceDaemonState(
            phase: .error,
            mode: currentMode,
            activeSessionId: activeSessionId,
            rmsLevel: 0,
            engineName: activeEngineLabel,
            statusText: message,
            errorMessage: message,
            heartbeatEpoch: now,
            standbyExpiresEpoch: standbyExpiresEpoch
        ))
        if keepCaptureStandby {
            queue.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self, self.currentPhase == .error, self.captureSource != nil else { return }
                self.enterStandbyOnQueue()
            }
        } else {
            liveActivity?.endAll()
        }
    }

    private func shutdownOnQueue() {
        gateLock.withLock { gateOpenRun = nil }
        activeRun?.cancel()
        activeRun = nil
        activeSessionId = nil
        currentMode = nil
        currentPhase = .cold
        standbyExpiresEpoch = nil

        standbyTimer?.cancel()
        standbyTimer = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil

        captureSource?.stop()
        captureSource = nil
        voiceSession?.trimMemory()
        liveActivity?.endAll()

        ipc.publishState(VoiceDaemonState(
            phase: .cold,
            mode: nil,
            activeSessionId: nil,
            rmsLevel: 0,
            engineName: activeEngineLabel,
            statusText: "",
            errorMessage: nil,
            heartbeatEpoch: Date().timeIntervalSince1970
        ))
    }

    private func startHeartbeatTimerOnQueue() {
        guard heartbeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.currentPhase != .cold else { return }
            self.publishDaemonStateOnQueue(rmsLevel: 0, notify: false)
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func publishDaemonStateOnQueue(rmsLevel: Int, statusOverride: String? = nil, notify: Bool = true) {
        let status: String
        if let statusOverride {
            status = statusOverride
        } else {
            switch currentPhase {
            case .cold: status = ""
            case .standby: status = "免跳转热待命中"
            case .preparing: status = "语音准备中…"
            case .listening: status = "正在聆听…"
            case .holding: status = "松开立即上屏"
            case .processing: status = "正在识别…"
            case .error: status = "语音识别异常"
            }
        }
        ipc.publishState(
            VoiceDaemonState(
                phase: currentPhase,
                mode: currentMode,
                activeSessionId: activeSessionId,
                rmsLevel: rmsLevel,
                engineName: activeEngineLabel,
                statusText: status,
                errorMessage: nil,
                heartbeatEpoch: Date().timeIntervalSince1970,
                standbyExpiresEpoch: standbyExpiresEpoch
            ),
            notify: notify
        )
    }
}
