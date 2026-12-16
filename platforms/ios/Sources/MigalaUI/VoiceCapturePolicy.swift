import Foundation

public struct VoiceCaptureReadiness {
    public enum Start { case wait, record, fail }
    public private(set) var installed = false
    private var failed = false
    private var pending = false
    private var loaded = false

    public init() {}

    public mutating func requestStart() -> Start {
        if failed { return .fail }
        pending = !loaded || !installed
        return pending ? .wait : .record
    }

    public mutating func cancelStart() { pending = false }

    @discardableResult public mutating func finishInstallation(success: Bool) -> Bool {
        installed = success
        failed = !success
        let notify = failed && pending
        if failed { pending = false }
        return notify
    }

    public mutating func pageLoaded() -> Bool {
        loaded = true
        return pending && requestStart() == .record
    }

    public mutating func terminated() {
        loaded = false
        pending = false
    }

    public var ready: Bool { installed && loaded }

    public func permitsMicrophone(mainFrame: Bool, microphone: Bool, scheme: String, host: String, port: Int) -> Bool {
        ready && mainFrame && microphone && scheme == "https" && host == "keyboard.tianshu.local" && (port == 0 || port == 443)
    }
}

public enum VoiceCapturePolicy {
    public static func isSessionActive(recording: UUID?, finalizing: UUID?) -> Bool {
        recording != nil || finalizing != nil
    }

    public static func canLoad(hasStore: Bool, hasRule: Bool, failed: Bool) -> Bool {
        hasStore && hasRule && !failed
    }

    public static func allowsNavigation(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" { return true }
        return url.scheme?.lowercased() == "https" && url.host?.lowercased() == "keyboard.tianshu.local" &&
            url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }
}
