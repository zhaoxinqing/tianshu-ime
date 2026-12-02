#if canImport(SwiftUI) && os(iOS)
import MigalaUI
import SwiftUI

@main
struct MigalaHostApp: App {
    var body: some Scene {
        WindowGroup {
            MigalaHostRootView()
        }
    }
}
#endif
