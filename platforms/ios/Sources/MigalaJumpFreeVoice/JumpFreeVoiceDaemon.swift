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

/// Production `AVAudioEngine` 16 kHz mono Int16 capture source with iOS background audio session support,
/// progressive `AVAudioSession` route fallbacks, interruption recovery, and zero-failure pure-Swift resampling.
public final class AVAudioEngineCaptureSource: PcmCaptureSource {
    private var audioEngine: AVAudioEngine?
    private var running = false
    private var sampleResidual: [Int16] = []
    private var resamplePos: Double = 0.0
    private let stateLock = NSLock()
    private let targetFrameSamples = 800 // 50 ms @ 16 kHz
    private var onFrameCallback: (@Sendable ([Int16]) -> Void)?
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    public init() {}

    deinit {
        stop()
    }

    public func start(onFrame: @escaping @Sendable ([Int16]) -> Void) throws {
        if running { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .denied:
            throw AsrEngineError.loadFailed("麦克风权限已被拒绝，请在「系统设置 → 隐私与安全性 → 麦克风」开启 Tianshu IME")
        case .undetermined:
            let granted = Self.requestRecordPermissionSync(session: session)
            guard granted else {
                throw AsrEngineError.loadFailed("尚未授予麦克风权限，请打开 Tianshu IME 主应用开启免跳转语音")
            }
        case .granted:
            break
        @unknown default:
            break
        }
        try configureAndActivateSession(session)
        #endif

        stateLock.withLock {
            sampleResidual.removeAll(keepingCapacity: true)
            resamplePos = 0.0
            onFrameCallback = onFrame
        }

        try rebuildAndStartEngine()
        registerAudioNotifications()
        running = true
    }

    public func stop() {
        removeAudioNotifications()
        running = false
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        stateLock.withLock {
            sampleResidual.removeAll()
            resamplePos = 0.0
            onFrameCallback = nil
        }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    #if os(iOS)
    private static func requestRecordPermissionSync(session: AVAudioSession) -> Bool {
        if Thread.isMainThread {
            return session.recordPermission == .granted
        }
        let sema = DispatchSemaphore(value: 0)
        var allowed = false
        session.requestRecordPermission { ok in
            allowed = ok
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 8.0)
        return allowed
    }

    private func configureAndActivateSession(_ session: AVAudioSession) throws {
        // Use `.allowBluetoothA2DP` (never `.allowBluetooth` HFP in standby, and never force 16kHz system rate)
        // so AirPods / system audio remain at full stereo quality and keyboard haptics stay active!
        let attempts: [(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)] = [
            (.playAndRecord, .default, [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]),
            (.playAndRecord, .default, [.mixWithOthers, .defaultToSpeaker]),
            (.record, .default, [.mixWithOthers]),
            (.record, .default, []),
        ]
        var lastError: Error?
        var configured = false
        for (cat, mode, opts) in attempts {
            do {
                try session.setCategory(cat, mode: mode, options: opts)
                configured = true
                break
            } catch {
                lastError = error
            }
        }
        if !configured, let lastError {
            throw AsrEngineError.loadFailed("音频会话配置失败（\(lastError.localizedDescription)）")
        }
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try? session.setPreferredIOBufferDuration(0.02)
        do {
            try session.setActive(true, options: [])
        } catch {
            throw AsrEngineError.loadFailed("无法激活麦克风会话（\(error.localizedDescription)）")
        }
    }
    #endif

    private func rebuildAndStartEngine() throws {
        if let old = audioEngine {
            old.inputNode.removeTap(onBus: 0)
            old.stop()
            audioEngine = nil
        }
        // CRITICAL: Instantiate a fresh `AVAudioEngine` AFTER `AVAudioSession.setActive(true)` so `inputNode`
        // never caches a pre-permission 0 Hz / 0 channel format on real iPhone hardware!
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        var hwFormat = inputNode.outputFormat(forBus: 0)
        if hwFormat.sampleRate <= 0 || hwFormat.channelCount == 0 {
            engine.reset()
            hwFormat = inputNode.inputFormat(forBus: 0)
        }
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AsrEngineError.loadFailed("麦克风硬件输入未就绪（采样率为 0），请检查麦克风权限或关闭占用麦克风的通话")
        }

        inputNode.removeTap(onBus: 0)
        // Pass `format: nil` so CoreAudio taps the input bus in its native Float32/Int16 hardware format without mismatch exceptions
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            self?.consumeHardwareBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AsrEngineError.loadFailed("启动麦克风音频引擎失败（\(error.localizedDescription)）")
        }
        self.audioEngine = engine
    }

    private func consumeHardwareBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameLen = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let srcRate = buffer.format.sampleRate
        guard frameLen > 0, channels > 0, srcRate > 0 else { return }

        var monoFloats = [Float](repeating: 0, count: frameLen)
        if let floatCh = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let ptr = floatCh[0]
                let invCh = 1.0 / Float(channels)
                for i in 0..<frameLen {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels {
                        sum += ptr[base + c]
                    }
                    monoFloats[i] = sum * invCh
                }
            } else {
                let ch0 = floatCh[0]
                if channels == 1 {
                    for i in 0..<frameLen { monoFloats[i] = ch0[i] }
                } else {
                    let ch1 = floatCh[1]
                    for i in 0..<frameLen { monoFloats[i] = 0.5 * (ch0[i] + ch1[i]) }
                }
            }
        } else if let int16Ch = buffer.int16ChannelData {
            let ptr = int16Ch[0]
            let stride = buffer.format.isInterleaved ? channels : 1
            for i in 0..<frameLen {
                monoFloats[i] = Float(ptr[i * stride]) / 32768.0
            }
        } else {
            return
        }

        let targetRate = Double(MigalaVoiceSampleRate)
        let step = srcRate / targetRate
        var framesToEmit: [[Int16]] = []
        var callback: (@Sendable ([Int16]) -> Void)?

        stateLock.withLock {
            callback = onFrameCallback
            if abs(srcRate - targetRate) < 1.0 {
                for s in monoFloats {
                    let clamped = max(-1.0, min(1.0, s))
                    sampleResidual.append(Int16(clamped * 32767.0))
                }
            } else if step >= 1.0 {
                // Downsample (e.g. 48000 Hz / 44100 Hz / 24000 Hz -> 16000 Hz) with boxcar averaging to prevent aliasing
                var pos = resamplePos
                let halfSpan = max(1, Int(step.rounded()) / 2)
                while Int(pos) < frameLen {
                    let center = Int(pos)
                    let lo = max(0, center - halfSpan + 1)
                    let hi = min(frameLen - 1, center + halfSpan)
                    var acc: Float = 0
                    var cnt: Int = 0
                    if lo <= hi {
                        for k in lo...hi {
                            acc += monoFloats[k]
                            cnt += 1
                        }
                    }
                    let avg = cnt > 0 ? (acc / Float(cnt)) : monoFloats[center]
                    let clamped = max(-1.0, min(1.0, avg))
                    sampleResidual.append(Int16(clamped * 32767.0))
                    pos += step
                }
                resamplePos = max(0.0, pos - Double(frameLen))
            } else {
                // Upsample (e.g. 8000 Hz Bluetooth HFP -> 16000 Hz) via linear interpolation
                var pos = resamplePos
                while Int(pos) < frameLen {
                    let i0 = Int(pos)
                    let i1 = min(frameLen - 1, i0 + 1)
                    let frac = Float(pos - Double(i0))
                    let val = monoFloats[i0] * (1.0 - frac) + monoFloats[i1] * frac
                    let clamped = max(-1.0, min(1.0, val))
                    sampleResidual.append(Int16(clamped * 32767.0))
                    pos += step
                }
                resamplePos = max(0.0, pos - Double(frameLen))
            }

            while sampleResidual.count >= targetFrameSamples {
                let chunk = Array(sampleResidual.prefix(targetFrameSamples))
                sampleResidual.removeFirst(targetFrameSamples)
                framesToEmit.append(chunk)
            }
        }

        if let callback {
            for chunk in framesToEmit {
                callback(chunk)
            }
        }
    }

    private func registerAudioNotifications() {
        removeAudioNotifications()
        #if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self, self.running else { return }
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if typeVal == AVAudioSession.InterruptionType.ended.rawValue {
                try? self.configureAndActivateSession(AVAudioSession.sharedInstance())
                try? self.rebuildAndStartEngine()
            }
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.running else { return }
            if self.audioEngine?.isRunning != true {
                try? self.configureAndActivateSession(AVAudioSession.sharedInstance())
                try? self.rebuildAndStartEngine()
            }
        }
        #endif
    }

    private func removeAudioNotifications() {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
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
        self.container.markVoiceBootstrapReady()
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
                    guard self.activeSessionId == capturedSessionId else { return }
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
