#if canImport(UIKit) && os(iOS)
import AppIntents
import MigalaJumpFreeVoice
import MigalaUI
import UIKit

@available(iOS 17.0, *)
struct MigalaKeyboardAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [MigalaVoiceIntentsPackage.self]
    }
}

@objc(KeyboardViewController)
final class KeyboardViewController: MigalaKeyboardViewController {}
#endif
