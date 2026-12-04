import CoreGraphics
import Foundation
import MigalaCoreKit
import MigalaUI

@inline(__always)
private func verify(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

private func waitUntil(timeout: TimeInterval = 2.5, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private final class VerifyMockEditor: MigalaEditorClient {
    var route: EditorRoute
    var before: String = ""
    var after: String = ""
    var selection: String?

    init(route: EditorRoute = EditorRoute()) {
        self.route = route
    }

    func documentContextBeforeInput() -> String? { before }
    func documentContextAfterInput() -> String? { after }
    func selectedText() -> String? { selection }
    func insertText(_ text: String) { before += text }
    func deleteBackward() { if !before.isEmpty { before.removeLast() } }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        if offset < 0 {
            let count = min(-offset, before.count)
            let moved = String(before.suffix(count))
            before.removeLast(count)
            after = moved + after
        } else if offset > 0 {
            let count = min(offset, after.count)
            let moved = String(after.prefix(count))
            after.removeFirst(count)
            before += moved
        }
    }

    func performEdit(_ kind: EditKind) {
        switch kind {
        case .left: adjustTextPosition(byCharacterOffset: -1)
        case .right: adjustTextPosition(byCharacterOffset: 1)
        case .lineStart, .up: adjustTextPosition(byCharacterOffset: -before.count)
        case .lineEnd, .down: adjustTextPosition(byCharacterOffset: after.count)
        default: break
        }
    }
}

func runAllChecks() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // main.swift -> MigalaVerifyRunner
        .deletingLastPathComponent() // MigalaVerifyRunner -> Tests
        .deletingLastPathComponent() // Tests -> ios
        .deletingLastPathComponent() // ios -> platforms
        .deletingLastPathComponent() // platforms -> repo root

    let sysDictPath = repoRoot.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
    let defaultSchemeURL = repoRoot.appendingPathComponent("shared-assets/schemes/migala3.json")
    let schemeJson = try String(contentsOf: defaultSchemeURL, encoding: .utf8)

    print("[1/4] Verifying MigalaCoreBridge (T9 Shuangpin, 26-Key Qwerty, Super Jianpin, Mixed EN, Predictions)...")
    let tmp1 = FileManager.default.temporaryDirectory.appendingPathComponent("migala-v1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp1, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp1) }

    guard let bridge = MigalaCoreBridge(
        dictPath: sysDictPath,
        userDictPath: tmp1.appendingPathComponent("u.sqlite3").path,
        schemeJson: schemeJson
    ) else {
        verify(false, "Failed to initialize MigalaCoreBridge")
        return
    }

    for ch in "8146" { bridge.inputKey(ch) }
    guard let s1 = bridge.snapshot() else { verify(false, "Missing snapshot"); return }
    verify(s1.composition.candidates.first?.text == "中国", "8146 should decode to 中国")
    verify(bridge.focusSlot(1), "focusSlot(1) should succeed")
    verify(bridge.selectCandidate(0), "selectCandidate(0) should succeed")
    verify(bridge.snapshot()?.committedText == "中国", "Committed text should be 中国")

    for ch in "96" { bridge.inputKey(ch) }
    verify(bridge.snapshot()?.composition.pinyinChoices.contains(where: { $0.spelling == "xiong" }) == true, "96 should map xiong")
    bridge.clear()

    verify(bridge.setMode(.qwertyQuanpin), "Switch to QwertyQuanpin")
    for ch in "shan" { bridge.inputPinyin(ch) }
    verify(bridge.snapshot()?.composition.candidates.first?.text == "山", "Exact syllable shan puts 山 at #1 ahead of prefix shang 上")
    bridge.clear()

    for ch in "ylsf" { bridge.inputPinyin(ch) }
    verify(bridge.snapshot()?.composition.candidates.contains(where: { $0.text == "一路顺风" }) == true, "Super Jianpin ylsf -> 一路顺风")
    bridge.clear()

    verify(bridge.setMode(.t9Shuangpin), "Switch back to T9Shuangpin")
    for ch in "8484" { bridge.inputKey(ch) }
    verify(bridge.lockSyllable(slot: 0, spelling: "zhi") && bridge.lockSyllable(slot: 1, spelling: "shi"), "Lock zhi + shi on 8484")
    let zhishiTop6 = (bridge.snapshot()?.composition.candidates ?? []).prefix(6).map(\.text)
    verify(zhishiTop6.contains("知识") && zhishiTop6.contains("只是") && !zhishiTop6.contains("知是"), "Real 2-char words preserved without fake char-splice 知是")
    bridge.clear()

    verify(bridge.setMode(.qwertyQuanpin), "Switch to QwertyQuanpin for mixed EN")

    for ch in "lianjiewifi" { bridge.inputPinyin(ch) }
    verify(bridge.snapshot()?.composition.candidates.contains(where: { $0.text.lowercased() == "连接wifi" }) == true, "Mixed EN lianjiewifi -> 连接WiFi")
    bridge.clear()

    let preds = bridge.predictNext(context: "今天去医院", limit: 8)
    verify(!preds.predictions.isEmpty, "Post-commit predictions should be non-empty")
    bridge.close()

    print("[2/4] Verifying Cross-Platform Assets (.migala-userdict.tsv SHA-256, Legacy Scheme)...")
    let tmp2 = FileManager.default.temporaryDirectory.appendingPathComponent("migala-v2-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp2) }
    let container2 = AppGroupContainer(customRootURL: tmp2)
    let assetStore = LocalAssetStore(container: container2, defaultSchemeJsonProvider: { schemeJson })

    if let learnBridge = MigalaCoreBridge(dictPath: sysDictPath, userDictPath: container2.userDictURL.path) {
        verify(learnBridge.learn(word: "天枢免跳转", pinyin: "tian shu mian tiao zhuan"), "Learn custom phrase")
        learnBridge.close()
    }
    let backupBytes = try assetStore.backupUserDictionary()
    let backupText = String(data: backupBytes, encoding: .utf8) ?? ""
    verify(backupText.contains("# migala-sha256 ") && backupText.contains("天枢免跳转"), "Backup TSV contains SHA-256 & learned word")

    let tampered = backupText.replacingOccurrences(of: "天枢免跳转", with: "篡改词条")
    var rejectedTamper = false
    do {
        try assetStore.restoreUserDictionary(tsvText: tampered)
    } catch {
        rejectedTamper = true
    }
    verify(rejectedTamper, "Tampered TSV backup must fail SHA-256 verification")
    try assetStore.restoreUserDictionary(tsvText: backupText)

    print("[3/4] Verifying InputSessionCoordinator, Dynamic Return Key, One-Handed & Password Privacy...")
    var latestPanel = ""
    var latestState = KeyboardUiState()
    let coord = InputSessionCoordinator(
        engineFactory: { MigalaCoreBridge(dictPath: sysDictPath, userDictPath: container2.userDictURL.path) },
        postToMain: { $0() },
        onRender: { p, s in latestPanel = p; latestState = s }
    )
    let editor = VerifyMockEditor(route: EditorRoute(panel: MigalaPanels.chinese, enterLabel: "发送"))
    coord.start(editor: editor, needsInputModeSwitchKey: true, clipboardSnippet: "9527")
    verify(latestState.clipboardSuggestion == "9527", "Clipboard pill shown in normal field")

    coord.accept(.text("“”", cursorInsidePair: true))
    verify(editor.before == "“" && editor.after == "”", "Paired quotes center cursor")
    editor.before = ""
    editor.after = ""

    for d in [8, 1, 4, 6] { coord.accept(.digit(d)) }
    waitUntil { latestState.composition.digits == [8, 1, 4, 6] && !latestState.composition.candidates.isEmpty }
    verify(latestState.composition.active, "Composition active for 8146")

    let preeditSegs = PreeditFormatter.buildSegments(for: latestState)
    verify(!preeditSegs.isEmpty, "Preedit segments built")

    let layout = KeyboardLayoutEngine()
    let keys = layout.build(
        panel: latestPanel,
        width: 390,
        height: 266,
        state: latestState,
        preeditSlotWidths: [44, 44],
        candidateWidth: { CGFloat($0.count * 18 + 24) }
    )
    verify(keys.first(where: { $0.control == "return_key" })?.label == "确定", "Return key switches to 确定 during composition")
    verify(!keys.contains(where: { $0.control.hasPrefix("preedit_slot_") }), "Top 14pt pinyin strip is visual-only with zero preedit_slot_ touch landmines")
    let topT9Cand = keys.first(where: { if case .select = $0.action { return true }; return false })
    verify(topT9Cand?.bounds.minY == 0 && topT9Cand?.bounds.height == 50, "9-key T9 candidate exposes full 0..50pt vertical touch hit-box")
    verify(keys.first(where: { $0.control == "expand" })?.bounds.height == 50, "Expand chevron exposes full 0..50pt vertical touch hit-box")

    let fullPinyinKeys = layout.build(
        panel: MigalaPanels.fullPinyin,
        width: 390,
        height: 266,
        state: latestState,
        preeditSlotWidths: [44, 44],
        candidateWidth: { CGFloat($0.count * 18 + 24) }
    )
    let topQwertyCand = fullPinyinKeys.first(where: { if case .select = $0.action { return true }; return false })
    verify(topQwertyCand?.bounds.minY == 0 && topQwertyCand?.bounds.height == 50, "26-key FullPinyin candidate exposes full 0..50pt vertical touch hit-box")

    // Verify strict bottom-row horizontal alignment across T9 Chinese, 26-key Chinese, English, Number & Symbols
    let idleUi = KeyboardUiState()
    let bT9 = layout.build(panel: MigalaPanels.chinese, width: 390, height: 266, state: idleUi, candidateWidth: { _ in 60 })
    let bQwerty = layout.build(panel: MigalaPanels.fullPinyin, width: 390, height: 266, state: idleUi, candidateWidth: { _ in 60 })
    let bEn = layout.build(panel: MigalaPanels.english, width: 390, height: 266, state: idleUi, candidateWidth: { _ in 60 })
    let bNum = layout.build(panel: MigalaPanels.number, width: 390, height: 266, state: idleUi, candidateWidth: { _ in 60 })
    let bSym = layout.build(panel: MigalaPanels.symbols, width: 390, height: 266, state: idleUi, candidateWidth: { _ in 60 })

    for fnLabel in ["123", "符", "中 / 英"] {
        guard let k1 = bT9.first(where: { $0.label == fnLabel })?.bounds,
              let k2 = bQwerty.first(where: { $0.label == fnLabel })?.bounds,
              let k3 = bEn.first(where: { $0.label == fnLabel })?.bounds else {
            verify(false, "Missing unified bottom key \(fnLabel)")
            return
        }
        verify(abs(k1.minX - k2.minX) < 0.01 && abs(k2.minX - k3.minX) < 0.01, "\(fnLabel) minX aligned across CN T9, CN 26-key & EN")
        verify(abs(k1.maxX - k2.maxX) < 0.01 && abs(k2.maxX - k3.maxX) < 0.01, "\(fnLabel) maxX aligned across CN T9, CN 26-key & EN")
    }
    if let numKey = bT9.first(where: { $0.label == "123" })?.bounds,
       let numBack = bNum.first(where: { $0.label == "返回" })?.bounds {
        verify(abs(numKey.minX - numBack.minX) < 0.01 && abs(numKey.maxX - numBack.maxX) < 0.01, "Number 返回 aligns with 123 key")
    }
    if let symKey = bT9.first(where: { $0.label == "符" })?.bounds,
       let symBack = bSym.first(where: { $0.label == "返回" })?.bounds {
        verify(abs(symKey.minX - symBack.minX) < 0.01 && abs(symKey.maxX - symBack.maxX) < 0.01, "Symbols 返回 aligns with 符 key")
    }

    coord.accept(.text(" ")) // Spacebar commits top candidate
    waitUntil { editor.before == "中国" && !latestState.predictions.isEmpty }
    verify(editor.before == "中国", "Spacebar committed 中国")
    verify(!latestState.predictions.isEmpty, "Post-commit predictions populated")

    let predKeys = layout.build(
        panel: latestPanel,
        width: 390,
        height: 266,
        state: latestState,
        candidateWidth: { CGFloat($0.count * 18 + 24) }
    )
    verify(!predKeys.contains(where: { $0.control == "mode_icon" || $0.control == "globe_switch" }), "Prediction bar omits mode/globe switch icons (Option A)")
    let firstPred = predKeys.first(where: { if case .selectPrediction = $0.action { return true }; return false })
    verify(firstPred?.bounds.minX == 4 && firstPred?.bounds.height == 50, "Predictions start cleanly at left edge (4pt) with full 50pt height")

    // Verify offline English word prediction, contractions (`dont -> don't`), typo rescue (`Teh -> The`), Space non-corruption & learning
    editor.before = ""
    coord.accept(.switchPanel(MigalaPanels.english))
    verify(latestPanel == MigalaPanels.english, "Switched to English panel")
    for ch in ["d", "o", "n", "t"] { coord.accept(.text(ch)) }
    waitUntil { editor.before == "dont" && latestState.composition.candidates.contains(where: { $0.text == "don't" }) }
    verify(editor.before == "dont" && latestState.composition.candidates.first?.text == "dont", "Literal English prefix sits at slot 0")
    if let dontIdx = latestState.composition.candidates.firstIndex(where: { $0.text == "don't" }) {
        let enCandKeys = layout.build(panel: MigalaPanels.english, width: 390, height: 266, state: latestState, candidateWidth: { CGFloat($0.count * 10 + 24) })
        let firstEnCand = enCandKeys.first(where: { if case .select = $0.action { return true }; return false })
        verify(firstEnCand?.bounds.height == 50, "English candidate strip occupies full 50pt header height")
        coord.accept(.select(index: dontIdx, candidate: latestState.composition.candidates[dontIdx]))
        verify(editor.before == "don't" && !latestState.composition.active, "Selecting don't replaces prefix cleanly")
    } else {
        verify(false, "Expected contraction don't for dont")
    }
    coord.accept(.text(" "))
    for ch in ["T", "e", "h"] { coord.accept(.text(ch)) }
    waitUntil { latestState.composition.candidates.contains(where: { $0.text == "The" }) }
    if let theIdx = latestState.composition.candidates.firstIndex(where: { $0.text == "The" }) {
        coord.accept(.select(index: theIdx, candidate: latestState.composition.candidates[theIdx]))
        verify(editor.before == "don't The", "Case-preserved typo rescue Teh -> The")
    } else {
        verify(false, "Expected case-preserved typo rescue The for Teh")
    }
    coord.accept(.text(" "))
    for ch in ["d", "e", "v"] { coord.accept(.text(ch)) }
    waitUntil { latestState.composition.active && latestState.composition.candidates.first?.text == "dev" }
    coord.accept(.text(" ")) // Spacebar on English must NOT overwrite literal `dev`
    verify(editor.before == "don't The dev " && !latestState.composition.active, "English Spacebar preserves literal word without forced auto-correction")

    var voiceState = latestState
    voiceState.voiceStatus = "正在录音…"
    voiceState.voiceRecording = true
    let voiceKeys = layout.build(panel: latestPanel, width: 390, height: 266, state: voiceState, candidateWidth: { _ in 60 })
    verify(!voiceKeys.contains(where: { $0.control == "tool_settings" || $0.control == "mode_icon" }), "v1.2.2 voice mode hides top toolbar")
    verify(voiceKeys.first(where: { $0.control == "voice_panel_primary" })?.bounds.height == 66, "v1.2.2 voice primary button enlarged to 66pt")

    // Password field blocks Chinese, clipboard, voice, and English word suggestions
    let pwEditor = VerifyMockEditor(route: EditorRoute(panel: MigalaPanels.english, enterLabel: "完成", allowChinese: false, allowLearning: false, privateInput: true))
    coord.start(editor: pwEditor, clipboardSnippet: "secret")
    verify(!latestState.allowChinese && latestState.clipboardSuggestion == nil && !coord.permitsVoice, "Secure field enforces strict privacy")
    for ch in ["p", "a", "s", "s"] { coord.accept(.text(ch)) }
    Thread.sleep(forTimeInterval: 0.05)
    verify(!latestState.composition.active && latestState.composition.candidates.isEmpty, "Password field suppresses English word suggestions")

    print("[4/4] Verifying Voice Commit and Manual Punctuation...")
    coord.commitDictation("不应写入。")
    verify(pwEditor.before == "pass", "Dictation is blocked in a private field")
    editor.before = ""
    editor.after = ""
    coord.start(editor: editor)
    coord.commitDictation("。！？")
    verify(editor.before.isEmpty, "Punctuation-only speech inserts nothing")
    coord.commitDictation("温度是 3.5，收到。？！")
    verify(editor.before == "温度是 3.5，收到", "Voice commit preserves interior punctuation and decimals")
    coord.accept(.text("。"))
    verify(editor.before == "温度是 3.5，收到。", "Manual punctuation is unaffected")

    print("ALL 4 IOS INTEGRATION VERIFICATION SUITES PASSED!")
}

try runAllChecks()
