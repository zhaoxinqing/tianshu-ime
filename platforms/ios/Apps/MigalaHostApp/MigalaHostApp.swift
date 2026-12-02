#if canImport(SwiftUI) && os(iOS)
import AppIntents
import MigalaJumpFreeVoice
import MigalaUI
import SwiftUI

@available(iOS 16.0, *)
struct MigalaHostAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [MigalaVoiceIntentsPackage.self]
    }
}

@main
struct MigalaHostApp: App {
    var body: some Scene {
        WindowGroup {
            MigalaHostRootView()
        }
    }
}
#endif
