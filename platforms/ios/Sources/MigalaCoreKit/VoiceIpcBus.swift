import Darwin
import Foundation

public struct VoiceIpcState: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public let id: UUID
        public let deadline: TimeInterval
        public var heartbeat: TimeInterval

        public func isReady(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            isAlive(at: time) && time + 1 < deadline
        }

        public func isAlive(at time: TimeInterval) -> Bool {
            time >= heartbeat && time - heartbeat < VoiceIpcBus.heartbeatSeconds && time < deadline
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable {
            case recording, released, result, failed
        }

        public let id: UUID
        public var phase: Phase
        public var deadline: TimeInterval
        public let recordingDeadline: TimeInterval
        public var text: String?
        public var capturing = false
    }

    public var window: Window?
    public var request: Request?
    public var stopRequested = false
    public var error: String?
}

/// The host owns the window. The keyboard owns one short-lived request within it.
/// Serialize changes across processes so cancel, release, and result publication cannot overwrite one another.
public struct VoiceIpcBus {
    public static let windowSeconds: TimeInterval = 180
    public static let maxRecordingSeconds: TimeInterval = 30
    fileprivate static let heartbeatSeconds: TimeInterval = 2
    private static let requestLease: TimeInterval = 1.5
    private static let resultSeconds: TimeInterval = 4

    public enum IPCError: Error { case notReady, busy }

    private let container: AppGroupContainer
    private let now: () -> TimeInterval

    public init(container: AppGroupContainer, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.container = container
        self.now = now
    }

    public func current() throws -> VoiceIpcState {
        try access { state, _ in state }
    }

    public func openWindow(id: UUID) throws {
        try access { state, time in
            state = VoiceIpcState(window: .init(id: id, deadline: time + Self.windowSeconds, heartbeat: time))
        }
    }

    public func heartbeat(window id: UUID) throws -> Bool {
        try access { state, time in
            guard state.window?.id == id, !state.stopRequested, let window = state.window,
                  time >= window.heartbeat, time < window.deadline else { return false }
            state.window?.heartbeat = time
            return true
        }
    }

    public func closeWindow(id: UUID, error: String? = nil) throws {
        try access { state, _ in
            guard state.window?.id == id else { return }
            state = VoiceIpcState(error: error)
        }
    }

    public func requestStop(window id: UUID) throws {
        try access { state, _ in
            guard state.window?.id == id else { return }
            state.stopRequested = true
            state.request = nil
        }
        DarwinNotifier.shared.post(DarwinNotifier.voiceCommand)
    }

    public func begin(window id: UUID, request requestID: UUID) throws {
        try access { state, time in
            guard let window = state.window, window.id == id, !state.stopRequested,
                  window.isReady(at: time) else { throw IPCError.notReady }
            guard state.request == nil else { throw IPCError.busy }
            state.request = .init(id: requestID, phase: .recording, deadline: time + Self.requestLease,
                                  recordingDeadline: min(time + Self.maxRecordingSeconds, window.deadline))
        }
        DarwinNotifier.shared.post(DarwinNotifier.voiceCommand)
    }

    public func renew(request id: UUID) throws -> Bool {
        try access { state, time in
            guard state.request?.id == id, state.request?.phase == .recording else { return false }
            guard let cutoff = state.request?.recordingDeadline, time < cutoff else { return false }
            state.request?.deadline = time + Self.requestLease
            return true
        }
    }

    public func acknowledge(window: UUID, request id: UUID) throws -> Bool {
        try access { state, time in
            guard state.window?.id == window, !state.stopRequested,
                  let request = state.request, request.id == id, request.phase == .recording,
                  time < request.recordingDeadline else { return false }
            state.request?.capturing = true
            return true
        }
    }

    public func release(request id: UUID) throws -> Bool {
        let released = try access { state, time in
            guard state.request?.id == id, state.request?.phase == .recording else { return false }
            guard let cutoff = state.request?.recordingDeadline, time < cutoff else { return false }
            state.request?.phase = .released
            state.request?.deadline = time + Self.resultSeconds
            return true
        }
        if released { DarwinNotifier.shared.post(DarwinNotifier.voiceCommand) }
        return released
    }

    public func cancel(request id: UUID) throws {
        try access { state, _ in
            if state.request?.id == id { state.request = nil }
        }
        DarwinNotifier.shared.post(DarwinNotifier.voiceCommand)
    }

    public func publish(window: UUID, request id: UUID, text: String?, error: String? = nil) throws {
        try access { state, time in
            guard state.window?.id == window, !state.stopRequested,
                  let request = state.request, request.id == id else { return }
            guard request.phase == .released || (request.phase == .recording && error != nil) else { return }
            state.request = .init(id: id, phase: error == nil ? .result : .failed,
                                  deadline: min(request.deadline, time + Self.resultSeconds),
                                  recordingDeadline: request.recordingDeadline, text: error ?? text)
        }
    }

    public func take(request id: UUID) throws -> VoiceIpcState.Request? {
        try access { state, _ in
            guard let request = state.request, request.id == id,
                  request.phase == .result || request.phase == .failed else { return nil }
            state.request = nil
            return request
        }
    }

    private func access<T>(_ operation: (inout VoiceIpcState, TimeInterval) throws -> T) throws -> T {
        guard container.isSharedContainer else { throw CocoaError(.fileReadNoPermission) }
        let lockURL = container.rootURL.appendingPathComponent("keyboard-dictation.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN) }
        let url = container.rootURL.appendingPathComponent("keyboard-dictation.json")
        var state: VoiceIpcState
        do {
            state = try JSONDecoder().decode(VoiceIpcState.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state = VoiceIpcState()
        } catch is DecodingError {
            state = VoiceIpcState()
        }
        let original = state
        let time = now()
        if let window = state.window, time < window.heartbeat || time >= window.deadline {
            state = VoiceIpcState()
        } else if let request = state.request, time >= request.deadline {
            state.request = nil
        }
        let result = try operation(&state, time)
        if original != state {
            try JSONEncoder().encode(state).write(to: url, options: [.atomic, .completeFileProtection])
        }
        return result
    }
}
