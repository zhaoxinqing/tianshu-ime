import Darwin
import Foundation

public struct PendingDictation: Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    fileprivate let createdAt: Date
}

/// Stores one explicitly completed transcript. Host and keyboard serialize updates on the same lock file.
public struct PendingDictationStore {
    private let container: AppGroupContainer
    private let now: () -> Date

    public init(container: AppGroupContainer, now: @escaping () -> Date = Date.init) {
        self.container = container
        self.now = now
    }

    @discardableResult
    public func save(_ text: String) throws -> PendingDictation {
        try withLock { url in
            let result = PendingDictation(id: UUID(), text: text, createdAt: now())
            try JSONEncoder().encode(result).write(to: url, options: [.atomic, .completeFileProtection])
            return result
        }
    }

    public func pending() throws -> PendingDictation? {
        try withLock(read)
    }

    /// Claims the exact result the user previewed before insertion, or removes it on explicit discard.
    public func take(id: UUID) throws -> PendingDictation? {
        try withLock { url in
            guard let result = try read(url), result.id == id else { return nil }
            try FileManager.default.removeItem(at: url)
            return result
        }
    }

    private func read(_ url: URL) throws -> PendingDictation? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let result = try JSONDecoder().decode(PendingDictation.self, from: data)
        guard now().timeIntervalSince(result.createdAt) < 10 * 60 else {
            try FileManager.default.removeItem(at: url)
            return nil
        }
        return result
    }

    private func withLock<T>(_ operation: (URL) throws -> T) throws -> T {
        guard container.isSharedContainer else { throw CocoaError(.fileReadNoPermission) }
        let lockURL = container.rootURL.appendingPathComponent("pending-dictation.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        // Bounded to milliseconds of file I/O normally. Fail promptly if the other process is suspended holding the lock.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN) }
        let url = container.rootURL.appendingPathComponent("pending-dictation.json")
        return try operation(url)
    }
}
