import Foundation
import MigalaCoreKit
import MigalaUI

func verifyKeyboardChecks() throws {
    verifyViewport()
    verifyNarrowKeys()
    var failures = [String]()
    let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: ios.appendingPathComponent("Sources/MigalaUI/KeyboardViewController.swift"), encoding: .utf8)
    let schemeURL = ios.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("shared-assets/schemes/migala3.json")
    guard let start = source.range(of: "return #\""),
          let end = source[start.upperBound...].range(of: "\"#"),
          let bundled = try JSONSerialization.jsonObject(with: Data(contentsOf: schemeURL)) as? NSDictionary,
          let fallback = try JSONSerialization.jsonObject(with: Data(source[start.upperBound..<end.lowerBound].utf8)) as? NSDictionary else {
        verify(false, "Expected bundled and inline keyboard schemes")
        return
    }
    verify(bundled == fallback, "fallback scheme differs")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let container = AppGroupContainer(customRootURL: root)
    let assets = LocalAssetStore(container: container) { KeyboardHostPolicy.defaultScheme(container: container, bundleURL: nil) }
    let invalid = LocalAssetStore(container: container) { throw LocalAssetError.invalidScheme("unavailable") }
    let dictionary = schemeURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("dicts/sys_dict.bin")
    verify(KeyboardHostPolicy.openEngine(container: container, assets: invalid, dictionary: nil, scheme: nil) == nil,
           "missing scheme makes opening retryable")
    verify(KeyboardHostPolicy.openEngine(container: container, assets: assets, dictionary: dictionary, scheme: schemeURL) != nil,
           "retry installs local keyboard assets and opens FFI")
    for action in [KeyboardAction.nextInputMode, .openSettings, .dismissKeyboard, .backspace, .text("A")] {
        verify(KeyboardHostPolicy.accepts(action, currentDocument: true), "current document routing")
        let standalone = action != .backspace && action != .text("A")
        verify(KeyboardHostPolicy.accepts(action, currentDocument: false) == standalone, "detached routing")
    }
    verify(KeyboardHostPolicy.lineEdgeOffset(.lineStart, context: "前\n👋你") == -2, "logical line start")
    verify(KeyboardHostPolicy.lineEdgeOffset(.lineEnd, context: "好啊\n后") == 2, "logical line end")
    verify(KeyboardHostPolicy.lineEdgeOffset(.lineStart, context: "a\r\nbc") == -2, "CRLF line start")
    verify(KeyboardHostPolicy.lineEdgeOffset(.lineEnd, context: "bc\r\na") == 2, "CRLF line end")
    for (name, separator) in [("CR", "\r"), ("NEL", "\u{0085}"), ("LS", "\u{2028}"), ("PS", "\u{2029}")] {
        verify(KeyboardHostPolicy.lineEdgeOffset(.lineStart, context: "a\(separator)bc") == -2, "\(name) line start")
        verify(KeyboardHostPolicy.lineEdgeOffset(.lineEnd, context: "bc\(separator)a") == 2, "\(name) line end")
    }
    verify(KeyboardHostPolicy.lineEdgeOffset(.lineStart, context: nil) == 0, "unreadable line start")
    verify(!source.contains("try? shared.ensureStaticAssetsInstalled"), "silent resource installation")
    verify(!source.contains("guard proxyAdapter.isCurrentDocument, coordinator.validatePosition()"), "controller global position veto")
    if source.contains("extensionContext?.open(url, completionHandler: nil)") { failures.append("unconditional second open") }
    for primarySuccess in [true, false] {
        var attempts = 0
        HostAppOpening.open(primary: { completion in
            attempts += 1
            completion(primarySuccess)
        }, fallback: { attempts += 1 })
        if attempts != (primarySuccess ? 1 : 2) { failures.append("host fallback \(primarySuccess)") }
    }
    let editor = VerifyMockEditor()
    let session = InputSessionCoordinator(engineFactory: { nil }, onRender: { _, _ in })
    editor.before = "上一行\n我👋"
    editor.after = "在这\n短"
    session.start(editor: editor)
    session.accept(.editCommand(.up))
    if editor.before != "上一" { failures.append("up") }
    editor.before = "上一行\n我👋"
    editor.after = "在这\n短语很长"
    session.start(editor: editor)
    session.accept(.editCommand(.down))
    if editor.before != "上一行\n我👋在这\n短语" { failures.append("down") }
    for command in [EditKind.up, .down, .selectAll, .paste] {
        editor.before = "abc"
        editor.after = ""
        session.start(editor: editor)
        session.accept(.editCommand(command))
        if session.state.notice.isEmpty || editor.before != "abc" { failures.append("silent \(command)") }
    }
    if KeyboardLayoutEngine.repeatDelay(after: 30) >= KeyboardLayoutEngine.repeatDelay(after: 1) {
        failures.append("backspace acceleration")
    }
    for width in [CGFloat(320), 390] {
        for mode in [MigalaInputMode.t9Shuangpin, .fourteenXiaohe, .xiaohe, .qwertyQuanpin] {
            let layout = KeyboardLayoutEngine()
            let state = KeyboardUiState(settings: KeyboardSettings(chineseMode: mode))
            let keys = layout.build(panel: mode.panelId, width: width, height: 266, state: state, candidateWidth: { _ in 56 })
            let letters = keys.filter {
                switch $0.action {
                case .digit, .pinyin: return true
                default: return false
                }
            }
            verify(!letters.isEmpty, "layout has code keys")
            for key in letters {
                let point = CGPoint(x: key.bounds.midX, y: key.bounds.midY)
                verify(KeyboardLayoutEngine.hitTest(point, in: keys) == key, "key center \(mode)")
            }
            if mode == .xiaohe || mode == .qwertyQuanpin {
                for (x, letter) in [(CGFloat(0.5), Character("a")), (width - 0.5, Character("l"))] {
                    let point = CGPoint(x: x, y: 131)
                    verify(KeyboardLayoutEngine.hitTest(point, in: keys)?.action == .pinyin(letter), "nearest staggered edge letter")
                }
            }
            for y in [77, 131, 185] {
                for x in 0..<Int(width) {
                    let point = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y))
                    if KeyboardLayoutEngine.hitTest(point, in: keys) == nil {
                        failures.append("dead zone \(mode) \(width) \(point)")
                        break
                    }
                }
            }
            let candidates = (0..<20).map { index in
                Candidate(text: String(repeating: "测", count: index + 1), pinyin: "ce", kind: .word, consumedSyllables: 1)
            }
            let composing = KeyboardUiState(composition: Composition(preedit: "ce", candidates: candidates), settings: state.settings)
            let strip = layout.build(panel: mode.panelId, width: width, height: 266, state: composing,
                                     candidateWidth: { CGFloat($0.count * 18 + 24) })
            let first = strip.first { $0.gesture == .stripScroll }
            verify(first?.accent == true && first?.label == "测" && layout.stripLimit > 0, "first visible, strip scrollable")
            let expanded = layout.build(panel: mode.panelId, width: width, height: 266, state: composing, expanded: true,
                                        candidateWidth: { CGFloat($0.count * 18 + 24) })
            let grid = expanded.filter { $0.gesture == .gridScroll && $0.action != nil }
            verify(!grid.isEmpty && grid.allSatisfy { $0.bounds.height >= 42 }, "expanded candidate targets")
            print("  HIT \(mode) \(width) min \(letters.map(\.bounds.width).min()!) × \(letters.map(\.bounds.height).min()!)")
        }
    }
    verify(failures.isEmpty, failures.joined(separator: ", "))
    print("  PASS logical line movement, edit feedback, edge keys, repeat, app opening and fallback scheme")
}
