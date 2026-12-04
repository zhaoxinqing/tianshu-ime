#if canImport(AppIntents) && os(iOS)
import AppIntents

/// Exposes the settings intent from the Swift package to the app bundle.
@available(iOS 17.0, *)
public struct MigalaVoiceIntentsPackage: AppIntentsPackage {
    public init() {}
}

/// Official iOS 16+/18+ AppIntent (`openAppWhenRun = true`) to open Tianshu IME settings from `KeyboardExtension`
/// (replaces legacy `UIApplication.openURL(_:)` which iOS 18 hard-blocks in keyboard extensions).
@available(iOS 16.0, *)
public struct OpenHostSettingsIntent: AppIntent {
    public static var title: LocalizedStringResource = "打开天枢输入法设置"
    public static var openAppWhenRun: Bool = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        return .result()
    }
}
#endif
