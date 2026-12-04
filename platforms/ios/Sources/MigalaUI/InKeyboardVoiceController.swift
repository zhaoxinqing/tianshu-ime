import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

#if canImport(WebKit) && canImport(UIKit) && os(iOS)
import AVFoundation
import os
import Speech
import UIKit

/// Captures audio on demand and sends it to Apple Speech for on-device recognition.
@MainActor
final class InKeyboardVoiceController {
    struct UiSnapshot: Equatable, Sendable {
        let status: String
        let subtitle: String
        let engineBadge: String
        let level: Int
        let recording: Bool
        let isError: Bool
        let needsBootstrap: Bool

        init(
            status: String,
            subtitle: String,
            engineBadge: String,
            level: Int,
            recording: Bool,
            isError: Bool,
            needsBootstrap: Bool
        ) {
            self.status = status
            self.subtitle = subtitle
            self.engineBadge = engineBadge
            self.level = level
            self.recording = recording
            self.isError = isError
            self.needsBootstrap = needsBootstrap
        }

        static let hidden = UiSnapshot(
            status: "",
            subtitle: "",
            engineBadge: "本地识别 · 不落盘",
            level: 0,
            recording: false,
            isError: false,
            needsBootstrap: false
        )
    }

    private static var sharedCapture: KeyboardWebAudioCapture?
    private static let audioSessionQueue = DispatchQueue(label: "org.zacard.migalaime.inkb-audio-session", qos: .userInitiated)
    private static let asrQueue = DispatchQueue(label: "org.zacard.migalaime.inkb-asr", qos: .userInteractive)
    private static let minHeadroomBytes = 24 * 1_048_576

    private let container: AppGroupContainer
    private weak var hostView: UIView?
    private let hasFullAccess: () -> Bool
    private let onUiUpdate: (UiSnapshot) -> Void
    private let onCommitSegment: (String) -> Void
    private let onOpenBootstrapURL: (URL) -> Void

    private var activeRunId: UUID?
    private var finalizingRunId: UUID?
    private enum Mode { case dictation, pushToTalk }
    private var activeMode: Mode?
    private var isStopping = false
    private var didStartCapture = false
    private var latestPartialText: String = ""
    private var currentLevel = 0
    private var lastUiTickTime: TimeInterval = 0
    private var wasOtherAudioPlaying = false
    private var speechEngineBox: SpeechEngineBox?

    /// Thread-safe wrapper confining `AppleOnDeviceSpeechEngine` mutations to `asrQueue`.
    private final class SpeechEngineBox: @unchecked Sendable {
        let engine: AppleOnDeviceSpeechEngine

        init(engine: AppleOnDeviceSpeechEngine) {
            self.engine = engine
        }
    }

    init(
        container: AppGroupContainer,
        hostView: UIView,
        hasFullAccess: @escaping () -> Bool,
        onUiUpdate: @escaping (UiSnapshot) -> Void,
        onCommitSegment: @escaping (String) -> Void,
        onOpenBootstrapURL: @escaping (URL) -> Void
    ) {
        self.container = container
        self.hostView = hostView
        self.hasFullAccess = hasFullAccess
        self.onUiUpdate = onUiUpdate
        self.onCommitSegment = onCommitSegment
        self.onOpenBootstrapURL = onOpenBootstrapURL
    }

    var isSessionActive: Bool {
        activeRunId != nil || finalizingRunId != nil
    }

    /// Pre-loads the 2×2 local HTML page when keyboard appears (0 mic usage -> 0 Dynamic Island dot!)
    /// so tapping `🎤` or holding `空格` opens the microphone ~150 ms faster.
    func prepareIdleIfAuthorized() {
        guard activeRunId == nil,
              let host = hostView,
              hasFullAccess(),
              hasMemoryHeadroom,
              isMicrophoneAuthorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return
        }
        if let existing = Self.sharedCapture {
            existing.attach(to: host)
        } else {
            Self.sharedCapture = KeyboardWebAudioCapture(host: host)
        }
    }

    func parkOnDisappear() {
        cancelActiveSession()
        Self.sharedCapture?.detach()
    }

    func evictOnMemoryWarning() {
        guard activeRunId == nil else { return }
        Self.sharedCapture?.tearDown()
        Self.sharedCapture = nil
    }

    func handle(_ action: KeyboardAction) {
        switch action {
        case .voiceDown:
            // Do NOT open the microphone on mere touch-down so accidental taps never flash the mic dot;
            // short-tap `.voice` or 220ms/260ms `.voiceHold` opens it cleanly on demand!
            break

        case .voice:
            if activeRunId != nil && !isStopping {
                finishCurrentSession()
                return
            }
            guard !isSessionActive else { return }
            startCaptureSession(mode: .dictation)

        case .voiceHold:
            if activeMode == .dictation, activeRunId != nil, !isStopping {
                finishCurrentSession()
                return
            }
            guard !isSessionActive else { return }
            startCaptureSession(mode: .pushToTalk)

        case .voiceRelease:
            if activeMode == .pushToTalk, activeRunId != nil, !isStopping {
                finishCurrentSession()
            }

        case .voiceCancel:
            cancelActiveSession()

        case .voiceBootstrap:
            if let url = URL(string: "migalaime://settings") {
                onOpenBootstrapURL(url)
            }

        default:
            break
        }
    }

    func cancelActiveSession() {
        let hadActive = (activeRunId != nil)
        activeRunId = nil
        finalizingRunId = nil
        activeMode = nil
        isStopping = false
        didStartCapture = false
        latestPartialText = ""
        currentLevel = 0

        if let box = speechEngineBox {
            speechEngineBox = nil
            Self.asrQueue.async {
                box.engine.cancel()
            }
        }
        if hadActive {
            Self.sharedCapture?.stop(immediate: true)
            scheduleResumeOtherAudioIfNeeded()
        }
        onUiUpdate(.hidden)
    }

    // MARK: - Session Startup & Permission Checks

    private var hasMemoryHeadroom: Bool {
        let avail = os_proc_available_memory()
        return avail == 0 || avail >= Self.minHeadroomBytes
    }

    private var isMicrophoneAuthorized: Bool {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return true
        case .undetermined: return container.isVoicePermissionsAuthorized
        default: return false
        }
    }

    private func startCaptureSession(mode: Mode) {
        guard hasFullAccess() else {
            onUiUpdate(UiSnapshot(
                status: "请开启「允许完全访问」",
                subtitle: "系统设置 → 通用 → 键盘 → Tianshu Keyboard 开启允许完全访问",
                engineBadge: "离线隐私保护",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            return
        }

        guard isMicrophoneAuthorized, SFSpeechRecognizer.authorizationStatus() == .authorized else {
            onUiUpdate(UiSnapshot(
                status: "语音权限未开启",
                subtitle: "打开天枢 → 离线语音 → 开启权限",
                engineBadge: "iOS 内置离线语音",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: true
            ))
            return
        }

        guard let host = hostView else { return }

        let runId = UUID()
        activeRunId = runId
        finalizingRunId = nil
        activeMode = mode
        isStopping = false
        didStartCapture = false
        latestPartialText = ""
        currentLevel = 0

        let engine = AppleOnDeviceSpeechEngine()
        let box = SpeechEngineBox(engine: engine)
        speechEngineBox = box

        onUiUpdate(UiSnapshot(
            status: mode == .pushToTalk ? "正在录音 · 松开上屏" : "正在录音…",
            subtitle: mode == .pushToTalk ? "按住说话，松手自动转写并关闭麦克风" : "请直接说话，说完点「说完了」立即释放麦克风",
            engineBadge: "iOS 内置离线 · 零联网",
            level: 0,
            recording: true,
            isError: false,
            needsBootstrap: false
        ))

        let capture = Self.sharedCapture ?? KeyboardWebAudioCapture(host: host)
        Self.sharedCapture = capture
        capture.attach(to: host)
        capture.onEvent = { [weak self] event in
            self?.handleCaptureEvent(event, runId: runId)
        }

        Self.asrQueue.async { [weak self] in
            do {
                try box.engine.start(onPartial: { partial in
                    Task { @MainActor in
                        guard let self, self.activeRunId == runId, !self.isStopping else { return }
                        self.latestPartialText = partial
                        self.publishRecordingUi()
                    }
                }, onFailure: {
                    Task { @MainActor in
                        guard let self, self.activeRunId == runId, !self.isStopping else { return }
                        self.showVoiceError(
                            message: "系统离线语音识别失败",
                            subtitle: AppleOnDeviceSpeechEngine.offlineKeyboardHint,
                            needsBootstrap: false
                        )
                    }
                })
            } catch {
                let errMsg = error.localizedDescription
                Task { @MainActor in
                    guard let self, self.activeRunId == runId else { return }
                    self.showVoiceError(message: "语音识别未就绪", subtitle: errMsg, needsBootstrap: false)
                }
                return
            }

            Self.audioSessionQueue.async { [weak self] in
                let session = AVAudioSession.sharedInstance()
                let otherPlaying = session.isOtherAudioPlaying
                try? session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothA2DP])
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                Task { @MainActor in
                    guard let self, self.activeRunId == runId, !self.isStopping else { return }
                    self.wasOtherAudioPlaying = self.wasOtherAudioPlaying || otherPlaying
                    capture.start(runID: runId)
                    self.watchCaptureStartup(runId: runId)
                }
            }
        }
    }

    private func handleCaptureEvent(_ event: KeyboardWebAudioCapture.Event, runId: UUID) {
        guard activeRunId == runId else { return }
        switch event {
        case .loaded:
            break

        case .started:
            didStartCapture = true
            publishRecordingUi()

        case .samples(let samples, let rmsPeak):
            currentLevel = rmsPeak
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUiTickTime >= 0.06 {
                lastUiTickTime = now
                if !isStopping {
                    publishRecordingUi()
                }
            }
            if let box = speechEngineBox {
                Self.asrQueue.async {
                    box.engine.append(samples: samples)
                }
            }

        case .stopped:
            guard isStopping else { return }
            finalizeSpeechRecognition(runId: runId)

        case .failed(let rawMsg):
            let isPerm = rawMsg.contains("NotAllowed") || rawMsg.contains("Permission")
            showVoiceError(
                message: isPerm ? "需要授权麦克风权限" : "无法打开麦克风（请检查是否有通话占用）",
                needsBootstrap: isPerm
            )

        case .processTerminated:
            Self.sharedCapture?.tearDown()
            Self.sharedCapture = nil
            showVoiceError(message: "系统语音采集进程已重置，请再点一次麦克风", needsBootstrap: false)
        }
    }

    private func watchCaptureStartup(runId: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.activeRunId == runId, !self.isStopping, !self.didStartCapture else { return }
            self.showVoiceError(
                message: "麦克风启动超时",
                subtitle: "确认语音权限已开启，退出通话后重试。",
                needsBootstrap: false
            )
        }
    }

    private func finishCurrentSession() {
        guard let runId = activeRunId, !isStopping else { return }
        isStopping = true
        onUiUpdate(UiSnapshot(
            status: "正在识别…",
            subtitle: latestPartialText.isEmpty ? "本地端侧转写中，麦克风即将释放…" : latestPartialText,
            engineBadge: "iOS 内置离线 · 零联网",
            level: 0,
            recording: false,
            isError: false,
            needsBootstrap: false
        ))
        Self.sharedCapture?.stop(immediate: false)

        // Safety fallback in case WebKit's `stopped` message is delayed > 500 ms
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(520)) { [weak self] in
            guard let self, self.activeRunId == runId, self.isStopping else { return }
            Self.sharedCapture?.stop(immediate: true)
            self.finalizeSpeechRecognition(runId: runId)
        }
    }

    private func finalizeSpeechRecognition(runId: UUID) {
        guard activeRunId == runId else { return }
        activeRunId = nil
        finalizingRunId = runId
        activeMode = nil
        isStopping = false
        guard let box = speechEngineBox else {
            finalizingRunId = nil
            onUiUpdate(.hidden)
            return
        }
        scheduleResumeOtherAudioIfNeeded()

        Self.asrQueue.async { [weak self] in
            let result = Result { try box.engine.finish() }
            Task { @MainActor in
                guard let self, self.finalizingRunId == runId else { return }
                self.finalizingRunId = nil
                self.speechEngineBox = nil
                self.latestPartialText = ""
                switch result {
                case .success(let transcript):
                    if let transcript { self.onCommitSegment(transcript) }
                    self.onUiUpdate(.hidden)
                case .failure:
                    self.showVoiceError(
                        message: "系统离线语音识别失败",
                        subtitle: AppleOnDeviceSpeechEngine.offlineKeyboardHint,
                        needsBootstrap: false
                    )
                }
            }
        }
    }

    private func showVoiceError(message: String, subtitle: String = "", needsBootstrap: Bool) {
        activeRunId = nil
        finalizingRunId = nil
        activeMode = nil
        isStopping = false
        latestPartialText = ""
        if let box = speechEngineBox {
            speechEngineBox = nil
            Self.asrQueue.async { box.engine.cancel() }
        }
        Self.sharedCapture?.stop(immediate: true)
        scheduleResumeOtherAudioIfNeeded()

        onUiUpdate(UiSnapshot(
            status: message,
            subtitle: needsBootstrap ? "打开天枢 → 离线语音 → 开启权限" : subtitle,
            engineBadge: "离线语音提示",
            level: 0,
            recording: false,
            isError: true,
            needsBootstrap: needsBootstrap
        ))
    }

    private func publishRecordingUi() {
        guard activeRunId != nil, !isStopping else { return }
        let isPtt = (activeMode == .pushToTalk)
        let defaultSub = isPtt ? "松手自动转写上屏 · 左滑或上滑取消" : "说完点下方「说完了」立即释放麦克风"
        onUiUpdate(UiSnapshot(
            status: isPtt ? "正在录音 · 松开上屏" : "正在录音…",
            subtitle: latestPartialText.isEmpty ? defaultSub : latestPartialText,
            engineBadge: "iOS 内置离线 · 零联网",
            level: currentLevel,
            recording: true,
            isError: false,
            needsBootstrap: false
        ))
    }

    private func scheduleResumeOtherAudioIfNeeded() {
        guard wasOtherAudioPlaying else { return }
        wasOtherAudioPlaying = false
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450)) { [weak self] in
            guard let self else { return }
            if self.activeRunId != nil {
                self.wasOtherAudioPlaying = true
                return
            }
            Self.audioSessionQueue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}
#endif
