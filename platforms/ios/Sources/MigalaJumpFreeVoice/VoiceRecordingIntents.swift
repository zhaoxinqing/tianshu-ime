import Foundation
import MigalaCoreKit

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

public struct MigalaVoiceActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var phase: VoiceDaemonPhase
        public var engineName: String
        public var statusText: String

        public init(phase: VoiceDaemonPhase, engineName: String, statusText: String) {
            self.phase = phase
            self.engineName = engineName
            self.statusText = statusText
        }
    }

    public var appName: String

    public init(appName: String = "天枢输入法") {
        self.appName = appName
    }
}

@available(iOS 16.2, *)
public final class SystemVoiceLiveActivityManager: VoiceLiveActivityManaging, @unchecked Sendable {
    public static let shared = SystemVoiceLiveActivityManager()
    private let lock = NSLock()
    private var currentActivity: Activity<MigalaVoiceActivityAttributes>?

    public init() {}

    public func startOrUpdate(phase: VoiceDaemonPhase, engineName: String, statusText: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = MigalaVoiceActivityAttributes.ContentState(
            phase: phase,
            engineName: engineName,
            statusText: statusText
        )
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(900))

        lock.lock()
        let existing = currentActivity ?? Activity<MigalaVoiceActivityAttributes>.activities.first
        lock.unlock()

        if let existing {
            lock.withLock { currentActivity = existing }
            Task {
                await existing.update(content)
            }
        } else {
            do {
                let created = try Activity.request(
                    attributes: MigalaVoiceActivityAttributes(),
                    content: content,
                    pushType: nil
                )
                lock.withLock { currentActivity = created }
            } catch {
                // Live Activity disabled by user or unavailable; background audio session still runs
            }
        }
    }

    public func endAll() {
        lock.withLock { currentActivity = nil }
        Task {
            for activity in Activity<MigalaVoiceActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
#endif

#if canImport(AppIntents) && os(iOS)
import AppIntents

/// iOS 17+ background intent to finish or stop voice dictation from Dynamic Island, Lock Screen,
/// or Keyboard Extension without bringing `HostApp` to the foreground (`openAppWhenRun = false`).
@available(iOS 17.0, *)
public struct StopVoiceDictationIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "结束天枢离线语音识别"
    public static var openAppWhenRun: Bool = false

    @Parameter(title: "会话 ID")
    public var sessionId: String?

    public init() {}

    public init(sessionId: String?) {
        self.sessionId = sessionId
    }

    public func perform() async throws -> some IntentResult {
        let container = AppGroupContainer()
        let ipc = VoiceIpcBus(container: container)
        let sid = sessionId ?? ipc.readState().activeSessionId ?? UUID().uuidString.lowercased()
        ipc.sendCommand(kind: .finish, sessionId: sid)
        JumpFreeVoiceDaemon.shared?.processPendingCommand()
        return .result()
    }
}

/// iOS 18+ `AudioRecordingIntent` + `LiveActivityIntent` (`openAppWhenRun = false`):
/// When bound to a SwiftUI `Button(intent:)` inside `MigalaKeyboardExtension` (or Control Center / Action Button),
/// iOS launches `HostApp` directly in the background with ZERO screen jump, grants microphone recording
/// privilege paired with the mandatory Live Activity, and streams offline recognition back to the keyboard!
@available(iOS 18.0, *)
public struct StartVoiceDictationIntent: AudioRecordingIntent, LiveActivityIntent {
    public static var title: LocalizedStringResource = "启动天枢免跳转离线语音"
    public static var description = IntentDescription("在不跳转离开当前聊天界面的前提下，启动天枢输入法纯本地离线语音转写。")
    public static var openAppWhenRun: Bool = false

    @Parameter(title: "会话 ID")
    public var sessionId: String

    public init() {
        self.sessionId = UUID().uuidString.lowercased()
    }

    public init(sessionId: String) {
        self.sessionId = sessionId
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        let container = AppGroupContainer()
        let prefs = ImePreferences()
        let voiceStore = VoiceModelStore(root: container.voiceModelsRoot)

        #if canImport(ActivityKit)
        // Apple requires `AudioRecordingIntent` to start a Live Activity immediately upon recording!
        SystemVoiceLiveActivityManager.shared.startOrUpdate(
            phase: .listening,
            engineName: "离线语音",
            statusText: "正在聆听 · 离线不联网"
        )
        let liveMgr: VoiceLiveActivityManaging? = SystemVoiceLiveActivityManager.shared
        #else
        let liveMgr: VoiceLiveActivityManaging? = nil
        #endif

        let daemon: JumpFreeVoiceDaemon
        if let shared = JumpFreeVoiceDaemon.shared {
            daemon = shared
        } else {
            let created = JumpFreeVoiceDaemon(
                container: container,
                preferences: prefs,
                voiceStore: voiceStore,
                liveActivity: liveMgr
            )
            JumpFreeVoiceDaemon.shared = created
            daemon = created
        }
        try daemon.startRecordingFromIntent(mode: .dictation, sessionId: sessionId)
        return .result()
    }
}
#endif
