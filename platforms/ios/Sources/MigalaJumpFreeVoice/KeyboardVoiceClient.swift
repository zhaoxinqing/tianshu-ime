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

    public init(
        ipc: VoiceIpcBus,
        hasFullAccess: @escaping () -> Bool = { true },
        postToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
        },
        onUiUpdate: @escaping (UiSnapshot) -> Void,
        onCommitSegment: @escaping (_ text: String, _ autoPunctuate: Bool) -> Void,
        onOpenBootstrapURL: @escaping (URL) -> Void = { _ in }
    ) {
        self.ipc = ipc
        self.hasFullAccess = hasFullAccess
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
        hasFullAccess() && ipc.isDaemonWarm()
    }

    public var isSessionActive: Bool {
        activeSessionId != nil
    }

    /// Binds to an active session started via iOS 18 `StartVoiceDictationIntent` (`openAppWhenRun = false`)
    /// so `KeyboardExtension` immediately displays the immersive voice panel and receives segments!
    public func attachIntentSession(sessionId: String, mode: VoiceIpcMode = .dictation) {
        guard checkFullAccessOrWarn() else { return }
        cancelDismissTimer()
        activeSessionId = sessionId
        activeMode = mode
        stopping = false
        attemptedTouchDown = false
        lastConsumedSegmentSeq = ipc.latestSegmentSeq()
        onUiUpdate(UiSnapshot(
            status: "正在聆听…",
            subtitle: "灵动岛后台免跳转录音中 · 说完点「说完了」自动带标点上屏",
            engineBadge: "免跳转 · 离线识别",
            level: 0,
            recording: true,
            isError: false,
            needsBootstrap: false
        ))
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
        attemptedTouchDown = false
        stopping = false
        if let sid = activeSessionId {
            ipc.sendCommand(kind: .cancel, sessionId: sid)
        }
        activeSessionId = nil
        activeMode = nil
        onUiUpdate(.hidden)
    }

    // MARK: - Daemon State & Segment Synchronization

    public func syncFromDaemonState() {
        drainSegments()
        let daemon = ipc.readState()
        guard let sid = activeSessionId else { return }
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
        let result = ipc.drainSegments(afterSeq: lastConsumedSegmentSeq, matchingSessionId: activeSessionId)
        lastConsumedSegmentSeq = result.newCursor
        for env in result.segments {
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
        if hasFullAccess() { return true }
        onUiUpdate(UiSnapshot(
            status: "需开启「允许完全访问」以启用免跳转语音",
            subtitle: "天枢输入法 100% 零联网，完全访问仅用于键盘与本地语音引擎进程间通信",
            engineBadge: "隐私保护 · 零网络",
            level: 0,
            recording: false,
            isError: true,
            needsBootstrap: false
        ))
        scheduleAutoDismiss(after: 3.5)
        return false
    }

    private func showColdBootstrapPrompt() {
        onUiUpdate(UiSnapshot(
            status: "激活后台免跳转语音守护",
            subtitle: "点击下方「一键激活」开启后台热待命，后续聊天内点麦克风或长按空格直接说话零跳转",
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
