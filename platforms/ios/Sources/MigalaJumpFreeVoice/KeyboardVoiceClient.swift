import Foundation
import MigalaCoreKit

/// Lightweight voice controller inside `KeyboardExtension` (`< 200 KB` memory, zero ONNX/audio buffers).
/// Drives Jump-Free Speech Recognition (`不跳转语音识别`) across both:
/// - Warm background standby (`< 5 ms` Darwin Notification IPC for short-tap VAD & Spacebar Push-to-Talk)
/// - Cold iOS 18+ background wakeup via `StartVoiceDictationIntent` (`AudioRecordingIntent`, `openAppWhenRun = false`)
public final class KeyboardVoiceClient {
    public struct UiSnapshot: Equatable, Sendable {
        public let status: String
        public let subtitle: String
        public let engineBadge: String
        public let level: Int
        public let recording: Bool
        public let isError: Bool
        public let needsBootstrap: Bool

        public init(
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

        public static let hidden = UiSnapshot(
            status: "",
            subtitle: "",
            engineBadge: "本地识别 · 不落盘",
            level: 0,
            recording: false,
            isError: false,
            needsBootstrap: false
        )
    }

    public static let bootstrapURLString = "migalaime://voice-daemon/start"

    public let ipc: VoiceIpcBus
    private let hasFullAccess: () -> Bool
    private let isSharedContainerAvailable: () -> Bool
    private let postToMain: (@escaping () -> Void) -> Void
    private let onUiUpdate: (UiSnapshot) -> Void
    private let onCommitSegment: (_ text: String, _ autoPunctuate: Bool) -> Void
    private let onOpenBootstrapURL: (URL) -> Void

    private var activeSessionId: String?
    private var activeMode: VoiceIpcMode?
    private var attemptedTouchDown = false
    private var stopping = false
    private var lastConsumedSegmentSeq: UInt64 = 0
    private var stateObserverToken: UUID?
    private var segmentObserverToken: UUID?
    private var noticeDismissWorkItem: DispatchWorkItem?
    private var intentWatchdogWorkItem: DispatchWorkItem?

    public init(
        ipc: VoiceIpcBus,
        hasFullAccess: @escaping () -> Bool = { true },
        isSharedContainerAvailable: @escaping () -> Bool = { true },
        postToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
        },
        onUiUpdate: @escaping (UiSnapshot) -> Void,
        onCommitSegment: @escaping (_ text: String, _ autoPunctuate: Bool) -> Void,
        onOpenBootstrapURL: @escaping (URL) -> Void = { _ in }
    ) {
        self.ipc = ipc
        self.hasFullAccess = hasFullAccess
        self.isSharedContainerAvailable = isSharedContainerAvailable
        self.postToMain = postToMain
        self.onUiUpdate = onUiUpdate
        self.onCommitSegment = onCommitSegment
        self.onOpenBootstrapURL = onOpenBootstrapURL
        self.lastConsumedSegmentSeq = ipc.latestSegmentSeq()

        self.stateObserverToken = DarwinNotifier.shared.observe(DarwinNotifier.voiceStateChanged) { [weak self] in
            self?.postToMain {
                self?.syncFromDaemonState()
            }
        }
        self.segmentObserverToken = DarwinNotifier.shared.observe(DarwinNotifier.voiceSegmentReady) { [weak self] in
            self?.postToMain {
                self?.drainSegments()
            }
        }
    }

    deinit {
        if let t = stateObserverToken {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceStateChanged, token: t)
        }
        if let s = segmentObserverToken {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceSegmentReady, token: s)
        }
    }

    public var isDaemonWarm: Bool {
        hasFullAccess() && isSharedContainerAvailable() && ipc.isDaemonWarm()
    }

    public var isSessionActive: Bool {
        activeSessionId != nil
    }

    /// Binds to an active session started via iOS 18 `StartVoiceDictationIntent` (`openAppWhenRun = false`)
    /// so `KeyboardExtension` immediately displays the minimal voice panel and receives segments,
    /// with a 1.2s watchdog fallback to one-tap bootstrap if background wakeup is unavailable.
    public func attachIntentSession(sessionId: String, mode: VoiceIpcMode = .dictation) {
        guard checkFullAccessOrWarn() else { return }
        cancelDismissTimer()
        intentWatchdogWorkItem?.cancel()
        activeSessionId = sessionId
        activeMode = mode
        stopping = false
        attemptedTouchDown = false
        lastConsumedSegmentSeq = ipc.latestSegmentSeq()
        onUiUpdate(UiSnapshot(
            status: "正在录音…",
            subtitle: "后台免跳转录音中",
            engineBadge: "免跳转 · 离线识别",
            level: 0,
            recording: true,
            isError: false,
            needsBootstrap: false
        ))

        let existing = ipc.readState()
        if existing.activeSessionId == sessionId,
           (existing.phase == .preparing || existing.phase == .listening || existing.phase == .holding) {
            syncFromDaemonState()
        }

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.activeSessionId == sessionId else { return }
            let daemon = self.ipc.readState()
            let alive = self.ipc.isDaemonWarm() && (daemon.phase == .listening || daemon.phase == .preparing || daemon.phase == .holding)
            if !alive {
                self.ipc.discardSegments(sessionId: sessionId)
                self.activeSessionId = nil
                self.activeMode = nil
                self.stopping = false
                self.showColdBootstrapPrompt()
            }
        }
        intentWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1200), execute: watchdog)
    }

    public func handle(_ action: KeyboardAction) {
        switch action {
        case .voiceDown:
            guard !stopping else { return }
            guard checkFullAccessOrWarn() else { return }
            guard ipc.isDaemonWarm() else {
                // Keep touch-down quiet when cold; either short-tap or hold will surface guidance
                attemptedTouchDown = false
                return
            }
            attemptedTouchDown = true
            if activeSessionId == nil {
                let sid = UUID().uuidString.lowercased()
                activeSessionId = sid
                activeMode = nil
                stopping = false
                lastConsumedSegmentSeq = ipc.latestSegmentSeq()
                cancelDismissTimer()
                ipc.sendCommand(kind: .startUncertain, sessionId: sid)
            }

        case .voice:
            let hadDown = attemptedTouchDown
            attemptedTouchDown = false
            guard !stopping else { return }
            guard checkFullAccessOrWarn() else { return }

            if activeMode == .dictation, let sid = activeSessionId {
                finishCurrentSession(sessionId: sid)
                return
            }

            guard ipc.isDaemonWarm() else {
                showColdBootstrapPrompt()
                return
            }

            if let sid = activeSessionId, hadDown {
                activeMode = .dictation
                ipc.sendCommand(kind: .chooseDictation, sessionId: sid)
            } else {
                let sid = UUID().uuidString.lowercased()
                activeSessionId = sid
                activeMode = .dictation
                stopping = false
                lastConsumedSegmentSeq = ipc.latestSegmentSeq()
                cancelDismissTimer()
                ipc.sendCommand(kind: .startDictation, sessionId: sid)
            }
            onUiUpdate(UiSnapshot(
                status: "正在聆听…",
                subtitle: "请直接说话，停顿自动分段上屏，说完点击「说完了」",
                engineBadge: "\(ipc.readState().engineName) · 免跳转",
                level: 0,
                recording: true,
                isError: false,
                needsBootstrap: false
            ))

        case .voiceHold:
            guard !stopping else { return }
            guard checkFullAccessOrWarn() else { return }
            if activeMode == .dictation, let sid = activeSessionId {
                finishCurrentSession(sessionId: sid)
                return
            }
            guard ipc.isDaemonWarm() else {
                showColdBootstrapPrompt()
                return
            }
            if let sid = activeSessionId {
                activeMode = .pushToTalk
                ipc.sendCommand(kind: .choosePushToTalk, sessionId: sid)
            } else {
                let sid = UUID().uuidString.lowercased()
                activeSessionId = sid
                activeMode = .pushToTalk
                stopping = false
                lastConsumedSegmentSeq = ipc.latestSegmentSeq()
                cancelDismissTimer()
                ipc.sendCommand(kind: .startPushToTalk, sessionId: sid)
            }
            onUiUpdate(UiSnapshot(
                status: "松开立即上屏",
                subtitle: "按住说话中 · 松手立即转写上屏，左滑或上滑取消",
                engineBadge: "\(ipc.readState().engineName) · 免跳转",
                level: 0,
                recording: true,
                isError: false,
                needsBootstrap: false
            ))

        case .voiceRelease:
            attemptedTouchDown = false
            if activeMode == .pushToTalk, !stopping, let sid = activeSessionId {
                finishCurrentSession(sessionId: sid)
            }

        case .voiceCancel:
            cancelActiveSession()

        case .voiceBootstrap:
            if let url = URL(string: Self.bootstrapURLString) {
                onOpenBootstrapURL(url)
            }
            onUiUpdate(.hidden)

        default:
            break
        }
    }

    public func cancelActiveSession() {
        cancelDismissTimer()
        intentWatchdogWorkItem?.cancel()
        intentWatchdogWorkItem = nil
        attemptedTouchDown = false
        stopping = false
        if let sid = activeSessionId {
            activeSessionId = nil
            ipc.discardSegments(sessionId: sid)
            ipc.sendCommand(kind: .cancel, sessionId: sid)
        }
        activeSessionId = nil
        activeMode = nil
        onUiUpdate(.hidden)
    }

    // MARK: - Daemon State & Segment Synchronization

    public func syncFromDaemonState() {
        guard let sid = activeSessionId else { return }
        drainSegments()
        guard activeSessionId == sid else { return }
        let daemon = ipc.readState()
        if let daemonSid = daemon.activeSessionId, daemonSid != sid, daemon.phase != .standby, daemon.phase != .cold {
            return
        }

        switch daemon.phase {
        case .preparing, .listening, .holding:
            let isPtt = (daemon.mode ?? activeMode) == .pushToTalk
            onUiUpdate(UiSnapshot(
                status: isPtt ? "松开立即上屏" : "正在聆听…",
                subtitle: isPtt
                    ? "按住说话中 · 松手立即转写上屏，左滑或上滑取消"
                    : "请直接说话，停顿自动分段上屏，说完点击「说完了」",
                engineBadge: "\(daemon.engineName) · 免跳转",
                level: daemon.rmsLevel,
                recording: true,
                isError: false,
                needsBootstrap: false
            ))

        case .processing:
            onUiUpdate(UiSnapshot(
                status: "正在识别…",
                subtitle: "正在本地离线转写文字，完成后自动返回键盘…",
                engineBadge: "\(daemon.engineName) · 本地不落盘",
                level: 0,
                recording: false,
                isError: false,
                needsBootstrap: false
            ))

        case .standby, .cold:
            // Daemon finished processing and returned to standby/idle!
            drainSegments()
            activeSessionId = nil
            activeMode = nil
            stopping = false
            onUiUpdate(.hidden)

        case .error:
            ipc.discardSegments(sessionId: sid)
            activeSessionId = nil
            activeMode = nil
            stopping = false
            let errMsg = daemon.errorMessage ?? daemon.statusText
            onUiUpdate(UiSnapshot(
                status: errMsg.isEmpty ? "离线语音未就绪" : errMsg,
                subtitle: "请检查麦克风权限或在天枢输入法主应用中导入 SenseVoice 模型",
                engineBadge: "离线语音提示",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            scheduleAutoDismiss(after: 2.8)
        }
    }

    public func drainSegments() {
        guard let sid = activeSessionId else { return }
        let result = ipc.drainSegments(afterSeq: lastConsumedSegmentSeq, matchingSessionId: sid)
        lastConsumedSegmentSeq = result.newCursor
        for env in result.segments {
            guard activeSessionId == sid else { return }
            onCommitSegment(env.text, env.mode == .dictation)
        }
    }

    private func finishCurrentSession(sessionId: String) {
        stopping = true
        ipc.sendCommand(kind: .finish, sessionId: sessionId)
        onUiUpdate(UiSnapshot(
            status: "正在识别…",
            subtitle: "正在本地离线转写文字，完成后自动返回键盘…",
            engineBadge: "本地识别 · 不落盘",
            level: 0,
            recording: false,
            isError: false,
            needsBootstrap: false
        ))
    }

    private func checkFullAccessOrWarn() -> Bool {
        if !hasFullAccess() {
            onUiUpdate(UiSnapshot(
                status: "请开启「允许完全访问」",
                subtitle: "设置 → 通用 → 键盘 → Tianshu Keyboard 开启允许完全访问",
                engineBadge: "隐私保护 · 零网络",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            scheduleAutoDismiss(after: 3.5)
            return false
        }
        if !isSharedContainerAvailable() {
            onUiUpdate(UiSnapshot(
                status: "键盘服务未就绪",
                subtitle: "请保留键盘扩展后重新安装天枢输入法",
                engineBadge: "服务状态",
                level: 0,
                recording: false,
                isError: true,
                needsBootstrap: false
            ))
            scheduleAutoDismiss(after: 4.0)
            return false
        }
        return true
    }

    private func showColdBootstrapPrompt() {
        onUiUpdate(UiSnapshot(
            status: "请点击「一键激活」开启语音待命",
            subtitle: "开启后台热待命后，任意聊天内点麦克风或长按空格直接说话零跳转",
            engineBadge: "免跳转语音引导",
            level: 0,
            recording: false,
            isError: false,
            needsBootstrap: true
        ))
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        cancelDismissTimer()
        let item = DispatchWorkItem { [weak self] in
            self?.onUiUpdate(.hidden)
        }
        noticeDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelDismissTimer() {
        noticeDismissWorkItem?.cancel()
        noticeDismissWorkItem = nil
    }
}
