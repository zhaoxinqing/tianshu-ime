#if canImport(SwiftUI) && os(iOS)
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
