import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

public enum VoiceCaptureCommand: Equatable {
    case start(VoiceIpcMode), finish, cancel, bootstrap, ignore

    public static func resolve(_ action: KeyboardAction, recording: VoiceIpcMode?, stopping: Bool,
                               finalizing: Bool) -> VoiceCaptureCommand {
        switch action {
        case .voiceCancel: return .cancel
        case .voiceBootstrap: return .bootstrap
        default: break
        }
        guard !stopping && !finalizing else { return .ignore }
        switch action {
        case .voice: return recording == nil ? .start(.dictation) : .finish
        case .voiceHold:
            if recording == .dictation { return .finish }
            return recording == nil ? .start(.pushToTalk) : .ignore
        case .voiceRelease: return recording == .pushToTalk ? .finish : .ignore
        default: return .ignore
        }
    }
}

#if canImport(WebKit) && canImport(UIKit) && os(iOS)
import AVFoundation
import os
import Speech
import UIKit

/// Default in-keyboard on-demand offline voice controller for iOS (`v1.2.6`).
///
/// Architecture (Hex-inspired zero-yellow-dot design):
/// - Captures audio ONLY while the user is actively dictating via `KeyboardWebAudioCapture` (`WebKit.GPU`)
/// - Feeds 16 kHz mono PCM directly in-process to `AppleOnDeviceSpeechEngine` (`requiresOnDeviceRecognition = true`)
/// - Immediately stops tracks & closes `AudioContext` on release -> **zero persistent Dynamic Island mic dot**,
///   **zero HostApp background daemon required**, and **zero network traffic**!
@MainActor
final class InKeyboardVoiceController {
    private static var sharedCapture: KeyboardWebAudioCapture?
    private static let audioSessionQueue = DispatchQueue(label: "org.zacard.migalaime.inkb-audio-session", qos: .userInitiated)
    private static let asrQueue = DispatchQueue(label: "org.zacard.migalaime.inkb-asr", qos: .userInteractive)
    private static let minHeadroomBytes = 24 * 1_048_576
    private static let frameSliceSamples = 800 // 50 ms @ 16 kHz for pause detector

    private let container: AppGroupContainer
    private weak var hostView: UIView?
    private let hasFullAccess: () -> Bool
    private let onUiUpdate: (KeyboardVoiceClient.UiSnapshot) -> Void
    private let onCommitSegment: (_ text: String, _ autoPunctuate: Bool) -> Void
    private let onOpenBootstrapURL: (URL) -> Void

    private var activeRunId: UUID?
    private var finalizingRunId: UUID?
    private var activeMode: VoiceIpcMode?
    private var isStopping = false
    private var latestPartialText: String = ""
    private var currentLevel: Int = 0
    private var lastUiTickTime: TimeInterval = 0
    private var wasOtherAudioPlaying = false
    private var speechEngineBox: SpeechEngineBox?
    private var autoDismissWorkItem: DispatchWorkItem?

    /// Thread-safe wrapper confining `AppleOnDeviceSpeechEngine` mutations to `asrQueue`.
    private final class SpeechEngineBox: @unchecked Sendable {
        let engine: AppleOnDeviceSpeechEngine
        var residual: [Int16] = []

        init(engine: AppleOnDeviceSpeechEngine) {
            self.engine = engine
        }
    }

    init(
        container: AppGroupContainer,
        hostView: UIView,
        hasFullAccess: @escaping () -> Bool,
        onUiUpdate: @escaping (KeyboardVoiceClient.UiSnapshot) -> Void,
        onCommitSegment: @escaping (_ text: String, _ autoPunctuate: Bool) -> Void,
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
        VoiceCapturePolicy.isSessionActive(recording: activeRunId, finalizing: finalizingRunId)
    }

    func attachExistingCaptureIfAuthorized() {
        guard let existing = Self.sharedCapture, activeRunId == nil,
              let host = hostView,
              hasFullAccess(),
              hasMemoryHeadroom,
              isMicrophoneAuthorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return
        }
        existing.attach(to: host)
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
        switch VoiceCaptureCommand.resolve(action, recording: activeMode, stopping: isStopping,
                                           finalizing: finalizingRunId != nil) {
        case .start(let mode): startCaptureSession(mode: mode)
        case .finish: finishCurrentSession()
        case .cancel: cancelActiveSession()
        case .bootstrap:
            if let url = URL(string: "migalaime://voice-permissions") {
                onOpenBootstrapURL(url)
            }
            onUiUpdate(.hidden)

        case .ignore: break
        }
    }

    func cancelActiveSession() {
        cancelAutoDismiss()
        let hadActive = (activeRunId != nil)
        activeRunId = nil
        finalizingRunId = nil
        activeMode = nil
        isStopping = false
        latestPartialText = ""
        currentLevel = 0

        if let box = speechEngineBox {
            speechEngineBox = nil
            Self.asrQueue.async {
                box.engine.close()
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
        AVAudioSession.sharedInstance().recordPermission == .granted || container.isVoicePermissionsAuthorized
    }

    private func startCaptureSession(mode: VoiceIpcMode) {
        cancelAutoDismiss()

        guard hasFullAccess() else {
            onUiUpdate(KeyboardVoiceClient.UiSnapshot(
                status: "请开启「允许完全访问」",
                subtitle: "系统设置 → 通用 → 键盘 → Tianshu Keyboard 开启允许完全访问",
                engineBadge: "离线隐私保护",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            scheduleAutoDismiss(after: 3.6)
            return
        }

        let micPerm = AVAudioSession.sharedInstance().recordPermission
        let speechPerm = SFSpeechRecognizer.authorizationStatus()
        if (!isMicrophoneAuthorized && micPerm != .granted) || speechPerm != .authorized {
            let denied = (micPerm == .denied || speechPerm == .denied || speechPerm == .restricted)
            onUiUpdate(KeyboardVoiceClient.UiSnapshot(
                status: denied ? "请开启麦克风与本地语音识别权限" : "首次使用请点「一键激活」完成语音授权",
                subtitle: denied
                    ? "点击下方按钮打开天枢输入法，前往系统设置开启权限（100% 端侧离线）"
                    : "请在天枢输入法中授权麦克风与本地语音识别",
                engineBadge: "iOS 内置离线语音",
                level: 0,
                recording: false,
                isError: denied,
                needsBootstrap: true
            ))
            return
        }

        guard AppleOnDeviceSpeechEngine.isSupportedOnDevice else {
            onUiUpdate(KeyboardVoiceClient.UiSnapshot(
                status: "尚未就绪系统离线中文语音包",
                subtitle: "请切到 iOS 系统自带键盘点一次听写自动下载中文离线包，之后永久离线可用",
                engineBadge: "iOS 内置离线语音",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            scheduleAutoDismiss(after: 4.2)
            return
        }

        guard let host = hostView else { return }

        let runId = UUID()
        activeRunId = runId
        finalizingRunId = nil
        activeMode = mode
        isStopping = false
        latestPartialText = ""
        currentLevel = 0

        let engine = AppleOnDeviceSpeechEngine()
        let box = SpeechEngineBox(engine: engine)
        speechEngineBox = box

        engine.setPartialHandler { [weak self] partial in
            Task { @MainActor in
                guard let self, self.activeRunId == runId, !self.isStopping else { return }
                self.latestPartialText = partial
                self.publishRecordingUi()
            }
        }

        onUiUpdate(KeyboardVoiceClient.UiSnapshot(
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
                try box.engine.load(modelDirectory: nil)
                try box.engine.start(mode: mode) { segment in
                    Task { @MainActor in
                        guard let self, self.activeRunId == runId || self.finalizingRunId == runId else { return }
                        self.latestPartialText = ""
                        self.onCommitSegment(segment, true)
                    }
                }
            } catch {
                let errMsg = error.localizedDescription
                Task { @MainActor in
                    guard let self, self.activeRunId == runId else { return }
                    self.failSession(message: errMsg, needsBootstrap: false)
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
                    capture.start()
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
                    box.residual.append(contentsOf: samples)
                    while box.residual.count >= Self.frameSliceSamples {
                        let chunk = Array(box.residual.prefix(Self.frameSliceSamples))
                        box.residual.removeFirst(Self.frameSliceSamples)
                        box.engine.append(samples: chunk)
                    }
                }
            }

        case .stopped:
            finalizeSpeechRecognition(runId: runId)

        case .failed(let rawMsg):
            let isPerm = rawMsg.contains("NotAllowed") || rawMsg.contains("Permission")
            failSession(
                message: isPerm ? "需要授权麦克风权限" : "无法打开麦克风（请检查是否有通话占用）",
                needsBootstrap: isPerm
            )

        case .offlineRuleFailure:
            Self.sharedCapture?.tearDown()
            Self.sharedCapture = nil
            failSession(message: "离线保护规则加载失败，请重新点按麦克风", needsBootstrap: false)

        case .processTerminated:
            Self.sharedCapture?.tearDown()
            Self.sharedCapture = nil
            failSession(message: "系统语音采集进程已重置，请再点一次麦克风", needsBootstrap: false)
        }
    }

    private func finishCurrentSession() {
        guard let runId = activeRunId, !isStopping else { return }
        isStopping = true
        onUiUpdate(KeyboardVoiceClient.UiSnapshot(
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
            self.finalizeSpeechRecognition(runId: runId)
        }
    }

    private func finalizeSpeechRecognition(runId: UUID) {
        guard activeRunId == runId else { return }
        let mode = activeMode ?? .dictation
        activeRunId = nil
        finalizingRunId = runId
        activeMode = nil
        isStopping = false
        let box = speechEngineBox
        speechEngineBox = nil

        scheduleResumeOtherAudioIfNeeded()

        guard let box else {
            finalizingRunId = nil
            onUiUpdate(.hidden)
            return
        }

        Self.asrQueue.async { [weak self] in
            if !box.residual.isEmpty {
                box.engine.append(samples: box.residual)
                box.residual.removeAll()
            }
            let remainder = box.engine.finish()
            box.engine.close()
            Task { @MainActor in
                guard let self else { return }
                let stillSameRun = (self.finalizingRunId == runId)
                if stillSameRun {
                    self.finalizingRunId = nil
                    if !remainder.isEmpty {
                        self.onCommitSegment(remainder, mode == .dictation || mode == .pushToTalk)
                    }
                }
                if self.activeRunId == nil {
                    self.latestPartialText = ""
                    self.onUiUpdate(.hidden)
                }
            }
        }
    }

    private func failSession(message: String, needsBootstrap: Bool) {
        activeRunId = nil
        finalizingRunId = nil
        activeMode = nil
        isStopping = false
        latestPartialText = ""
        if let box = speechEngineBox {
            speechEngineBox = nil
            Self.asrQueue.async { box.engine.close() }
        }
        Self.sharedCapture?.stop(immediate: true)
        scheduleResumeOtherAudioIfNeeded()

        onUiUpdate(KeyboardVoiceClient.UiSnapshot(
            status: message,
            subtitle: needsBootstrap ? "点击「一键激活」前往天枢输入法完成系统授权" : "",
            engineBadge: "离线语音提示",
            level: 0,
            recording: false,
            isError: !needsBootstrap,
            needsBootstrap: needsBootstrap
        ))
        if !needsBootstrap {
            scheduleAutoDismiss(after: 2.8)
        }
    }

    private func publishRecordingUi() {
        guard activeRunId != nil, !isStopping else { return }
        let isPtt = (activeMode == .pushToTalk)
        let defaultSub = isPtt ? "松手自动转写上屏 · 左滑或上滑取消" : "说完点下方「说完了」立即释放麦克风"
        onUiUpdate(KeyboardVoiceClient.UiSnapshot(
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

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        cancelAutoDismiss()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activeRunId == nil else { return }
            self.onUiUpdate(.hidden)
        }
        autoDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelAutoDismiss() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
    }
}
#endif
