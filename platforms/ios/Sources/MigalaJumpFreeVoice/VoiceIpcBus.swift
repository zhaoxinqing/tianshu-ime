import Darwin
import Foundation
import MigalaCoreKit

public enum VoiceIpcMode: String, Codable, Sendable {
    case dictation = "dictation"
    case pushToTalk = "push_to_talk"
}

public enum VoiceDaemonPhase: String, Codable, Sendable {
    case cold = "cold"
    case standby = "standby"
    case preparing = "preparing"
    case listening = "listening"
    case holding = "holding"
    case processing = "processing"
    case error = "error"
}

public enum VoiceCommandKind: String, Codable, Sendable {
    case startUncertain = "start_uncertain"
    case startDictation = "start_dictation"
    case startPushToTalk = "start_push_to_talk"
    case chooseDictation = "choose_dictation"
    case choosePushToTalk = "choose_push_to_talk"
    case finish = "finish"
    case cancel = "cancel"
    case enterStandby = "enter_standby"
    case stopStandby = "stop_standby"
    case ping = "ping"
}

public struct VoiceDaemonState: Equatable, Codable, Sendable {
    public var seq: UInt64
    public var phase: VoiceDaemonPhase
    public var mode: VoiceIpcMode?
    public var activeSessionId: String?
    public var rmsLevel: Int
    public var engineName: String
    public var statusText: String
    public var errorMessage: String?
    public var heartbeatEpoch: TimeInterval
    public var standbyExpiresEpoch: TimeInterval?

    public init(
        seq: UInt64 = 0,
        phase: VoiceDaemonPhase = .cold,
        mode: VoiceIpcMode? = nil,
        activeSessionId: String? = nil,
        rmsLevel: Int = 0,
        engineName: String = "本地离线引擎",
        statusText: String = "",
        errorMessage: String? = nil,
        heartbeatEpoch: TimeInterval = 0,
        standbyExpiresEpoch: TimeInterval? = nil
    ) {
        self.seq = seq
        self.phase = phase
        self.mode = mode
        self.activeSessionId = activeSessionId
        self.rmsLevel = rmsLevel
        self.engineName = engineName
        self.statusText = statusText
        self.errorMessage = errorMessage
        self.heartbeatEpoch = heartbeatEpoch
        self.standbyExpiresEpoch = standbyExpiresEpoch
    }
}

public struct VoiceIpcCommand: Equatable, Codable, Sendable {
    public let seq: UInt64
    public let sessionId: String
    public let kind: VoiceCommandKind
    public let createdAtEpoch: TimeInterval

    public init(
        seq: UInt64,
        sessionId: String,
        kind: VoiceCommandKind,
        createdAtEpoch: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.seq = seq
        self.sessionId = sessionId
        self.kind = kind
        self.createdAtEpoch = createdAtEpoch
    }
}

public struct VoiceSegmentEnvelope: Equatable, Codable, Sendable {
    public let seq: UInt64
    public let sessionId: String
    public let mode: VoiceIpcMode
    public let text: String
    public let createdAtEpoch: TimeInterval

    public init(
        seq: UInt64,
        sessionId: String,
        mode: VoiceIpcMode,
        text: String,
        createdAtEpoch: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.seq = seq
        self.sessionId = sessionId
        self.mode = mode
        self.text = text
        self.createdAtEpoch = createdAtEpoch
    }
}

private struct SegmentQueueFile: Codable {
    var nextSeq: UInt64
    var items: [VoiceSegmentEnvelope]
    var cancelled: [String: TimeInterval]? = nil
}

/// Atomic file + Darwin Notification IPC bus inside App Group `group.org.zacard.migalaime/voice-ipc/`.
/// Achieves `< 5 ms` command & segment round-trip between `KeyboardExtension` and `HostApp` with zero networking.
public final class VoiceIpcBus: @unchecked Sendable {
    private static let maxQueuedSegments = 32
    public static let defaultHeartbeatTimeout: TimeInterval = 6.5

    public let ipcDirectory: URL
    private let lock = NSLock()
    private var localCmdSeq: UInt64 = 0
    private var localStateSeq: UInt64 = 0

    private var stateFileURL: URL { ipcDirectory.appendingPathComponent("daemon_state.json") }
    private var commandFileURL: URL { ipcDirectory.appendingPathComponent("command.json") }
    private var segmentsFileURL: URL { ipcDirectory.appendingPathComponent("segments.json") }

    public init(container: AppGroupContainer) {
        self.ipcDirectory = container.voiceIpcDir
        try? FileManager.default.createDirectory(at: ipcDirectory, withIntermediateDirectories: true)
    }

    public init(ipcDirectory: URL) {
        self.ipcDirectory = ipcDirectory
        try? FileManager.default.createDirectory(at: ipcDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Daemon State (HostApp writes, KeyboardExtension & HostApp UI read)

    public func readState() -> VoiceDaemonState {
        guard let data = try? Data(contentsOf: stateFileURL),
              let decoded = try? JSONDecoder().decode(VoiceDaemonState.self, from: data) else {
            return VoiceDaemonState()
        }
        return decoded
    }

    public func isDaemonWarm(
        now: TimeInterval = Date().timeIntervalSince1970,
        maxStaleness: TimeInterval = VoiceIpcBus.defaultHeartbeatTimeout
    ) -> Bool {
        let state = readState()
        guard state.phase != .cold else { return false }
        if let exp = state.standbyExpiresEpoch, state.phase == .standby, now >= exp {
            return false
        }
        return (now - state.heartbeatEpoch) <= maxStaleness
    }

    public func publishState(_ state: VoiceDaemonState, notify: Bool = true) {
        var copy = state
        copy.seq = lock.withLock {
            let base = max(localStateSeq, readState().seq)
            localStateSeq = base &+ 1
            return localStateSeq
        }
        if copy.heartbeatEpoch <= 0 {
            copy.heartbeatEpoch = Date().timeIntervalSince1970
        }
        guard let data = try? JSONEncoder().encode(copy) else { return }
        atomicWrite(data, to: stateFileURL)
        if notify {
            DarwinNotifier.shared.post(DarwinNotifier.voiceStateChanged)
        }
    }

    // MARK: - Commands (KeyboardExtension writes, HostApp reads)

    @discardableResult
    public func sendCommand(kind: VoiceCommandKind, sessionId: String) -> VoiceIpcCommand {
        let seq: UInt64 = lock.withLock {
            let prev = readCommand()?.seq ?? 0
            localCmdSeq = max(localCmdSeq, prev) &+ 1
            return localCmdSeq
        }
        let cmd = VoiceIpcCommand(seq: seq, sessionId: sessionId, kind: kind)
        if let data = try? JSONEncoder().encode(cmd) {
            atomicWrite(data, to: commandFileURL)
            DarwinNotifier.shared.post(DarwinNotifier.voiceCommand)
        }
        return cmd
    }

    public func readCommand() -> VoiceIpcCommand? {
        guard let data = try? Data(contentsOf: commandFileURL),
              let cmd = try? JSONDecoder().decode(VoiceIpcCommand.self, from: data) else {
            return nil
        }
        return cmd
    }

    // MARK: - Recognized Text Segments Ring Queue (HostApp appends, KeyboardExtension consumes)

    private func editQueue<Value>(_ update: (inout SegmentQueueFile) -> Value) -> Value? {
        let file = ipcDirectory.appendingPathComponent("segments.lock")
        let descriptor = open(file.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { return nil }
        defer { flock(descriptor, LOCK_UN) }
        var queue = readSegmentQueue()
        let cutoff = Date().timeIntervalSince1970 - 60
        queue.items.removeAll { $0.createdAtEpoch < cutoff }
        queue.cancelled = queue.cancelled?.filter { $0.value >= cutoff }
        let result = update(&queue)
        guard let data = try? JSONEncoder().encode(queue) else { return nil }
        do { try data.write(to: segmentsFileURL, options: .atomic) } catch { return nil }
        return result
    }

    public func latestSegmentSeq() -> UInt64 {
        editQueue { max(1, $0.nextSeq) - 1 } ?? 0
    }

    public func discardSegments(sessionId: String) {
        _ = editQueue { queue in
            queue.items.removeAll { $0.sessionId == sessionId }
            var cancelled = queue.cancelled ?? [:]
            cancelled[sessionId] = Date().timeIntervalSince1970
            queue.cancelled = cancelled
        }
    }

    @discardableResult
    public func publishSegment(sessionId: String, mode: VoiceIpcMode, text: String) -> VoiceSegmentEnvelope? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let result = editQueue { queue -> VoiceSegmentEnvelope? in
            guard queue.cancelled?[sessionId] == nil else { return nil }
            let seq = max(queue.nextSeq, (queue.items.last?.seq ?? 0) &+ 1)
            let env = VoiceSegmentEnvelope(seq: seq, sessionId: sessionId, mode: mode, text: cleaned)
            queue.items.append(env)
            if queue.items.count > Self.maxQueuedSegments {
                queue.items.removeFirst(queue.items.count - Self.maxQueuedSegments)
            }
            queue.nextSeq = seq &+ 1
            return env
        }
        guard let envelope = result ?? nil else { return nil }
        DarwinNotifier.shared.post(DarwinNotifier.voiceSegmentReady)
        return envelope
    }

    public func drainSegments(afterSeq lastSeenSeq: UInt64, matchingSessionId sessionId: String?) -> (segments: [VoiceSegmentEnvelope], newCursor: UInt64) {
        guard let sessionId, !sessionId.isEmpty else { return ([], lastSeenSeq) }
        return editQueue { queue in
            let matched = queue.items.filter { $0.sessionId == sessionId && $0.seq > lastSeenSeq }
            queue.items.removeAll { $0.sessionId == sessionId }
            return (matched, matched.last?.seq ?? lastSeenSeq)
        } ?? ([], lastSeenSeq)
    }

    private func readSegmentQueue() -> SegmentQueueFile {
        guard let data = try? Data(contentsOf: segmentsFileURL),
              let q = try? JSONDecoder().decode(SegmentQueueFile.self, from: data) else {
            return SegmentQueueFile(nextSeq: 1, items: [])
        }
        return q
    }

    private func atomicWrite(_ data: Data, to url: URL) {
        let tmp = ipcDirectory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}
