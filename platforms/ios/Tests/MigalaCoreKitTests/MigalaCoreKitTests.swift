import CoreGraphics
import Foundation
import XCTest
import zlib
@testable import MigalaCoreKit

private final class MockEditor: MigalaEditorClient {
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

    func insertText(_ text: String) {
        before += text
    }

    func deleteBackward() {
        if !before.isEmpty { before.removeLast() }
    }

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
        case .lineStart, .up:
            adjustTextPosition(byCharacterOffset: -before.count)
        case .lineEnd, .down:
            adjustTextPosition(byCharacterOffset: after.count)
        default: break
        }
    }
}

final class MigalaCoreKitTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MigalaCoreKitTests.swift -> MigalaCoreKitTests
            .deletingLastPathComponent() // MigalaCoreKitTests -> Tests
            .deletingLastPathComponent() // Tests -> ios
            .deletingLastPathComponent() // ios -> platforms
            .deletingLastPathComponent() // platforms -> repo root
    }

    private var sysDictPath: String {
        repoRoot.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
    }

    private var defaultSchemeURL: URL {
        repoRoot.appendingPathComponent("shared-assets/schemes/migala3.json")
    }

    func testThreeModesSuperJianpinMixedEnglishAndSyllableLocking() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-ios-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let schemeJson = try String(contentsOf: defaultSchemeURL, encoding: .utf8)
        let userDb = tmpDir.appendingPathComponent("user.sqlite3").path
        guard let bridge = MigalaCoreBridge(dictPath: sysDictPath, userDictPath: userDb, schemeJson: schemeJson) else {
            XCTFail("Failed to open MigalaCoreBridge")
            return
        }

        // 1. T9 Shuangpin: 8146 -> 中国, 96 -> 雄 (regression check)
        for ch in "8146" { bridge.inputKey(ch) }
        var snap = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(snap.composition.candidates.first?.text, "中国")
        XCTAssertFalse(snap.composition.pinyinChoices.isEmpty)
        XCTAssertTrue(bridge.focusSlot(1))
        XCTAssertTrue(bridge.selectCandidate(0))
        snap = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(snap.committedText, "中国")

        for ch in "96" { bridge.inputKey(ch) }
        snap = try XCTUnwrap(bridge.snapshot())
        XCTAssertTrue(snap.composition.pinyinChoices.contains(where: { $0.spelling == "xiong" }))
        bridge.clear()

        // 2. 26-Key Qwerty Quanpin + Super Jianpin (`ylsf -> 一路顺风`) + Mixed English (`lianjiewifi`)
        XCTAssertTrue(bridge.setMode(.qwertyQuanpin))
        for ch in "ylsf" { bridge.inputPinyin(ch) }
        snap = try XCTUnwrap(bridge.snapshot())
        XCTAssertTrue(snap.composition.candidates.contains(where: { $0.text == "一路顺风" }))
        bridge.clear()

        for ch in "lianjiewifi" { bridge.inputPinyin(ch) }
        snap = try XCTUnwrap(bridge.snapshot())
        XCTAssertTrue(snap.composition.candidates.contains(where: { $0.text.lowercased() == "连接wifi" }))
        bridge.clear()

        // 3. Stage-1 Next-word Predictions
        let preds = bridge.predictNext(context: "今天去医院", limit: 8)
        XCTAssertFalse(preds.predictions.isEmpty)
    }

    func testCrossPlatformUserDictBackupChecksumAndLegacySchemeMigration() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-assets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let container = AppGroupContainer(customRootURL: tmpDir)
        let defaultJson = try String(contentsOf: defaultSchemeURL, encoding: .utf8)
        let store = LocalAssetStore(container: container, defaultSchemeJsonProvider: { defaultJson })

        // Legacy `0` finals migration to `8`
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(defaultJson.utf8)) as? [String: Any])
        var finals = try XCTUnwrap(obj["finals"] as? [String: [String]])
        finals["0"] = ["un"]
        finals["8"] = ["iu", "eng", "u", "v", "ei"]
        obj["finals"] = finals
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let legacyJson = try XCTUnwrap(String(data: legacyData, encoding: .utf8))
        let installed = try store.installScheme(json: legacyJson)
        XCTAssertEqual(installed.name, "米旮旯3")
        XCTAssertNotNil(installed.hints)

        // Learn a word, export `.migala-userdict.tsv` with SHA-256, verify tamper rejection & restore
        let bridge = try XCTUnwrap(MigalaCoreBridge(dictPath: sysDictPath, userDictPath: container.userDictURL.path))
        XCTAssertTrue(bridge.learn(word: "天枢输入法", pinyin: "tian shu shu ru fa"))
        bridge.close()

        let backupBytes = try store.backupUserDictionary()
        let backupStr = try XCTUnwrap(String(data: backupBytes, encoding: .utf8))
        XCTAssertTrue(backupStr.contains("# migala-sha256 "))
        XCTAssertTrue(backupStr.contains("天枢输入法"))

        // Tampered payload must fail SHA-256 check
        let tampered = backupStr.replacingOccurrences(of: "天枢输入法", with: "篡改输入法")
        XCTAssertThrowsError(try store.restoreUserDictionary(tsvText: tampered))

        // Valid backup merges cleanly into a fresh container
        let tmpDir2 = FileManager.default.temporaryDirectory.appendingPathComponent("migala-assets2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir2) }
        let store2 = LocalAssetStore(container: AppGroupContainer(customRootURL: tmpDir2), defaultSchemeJsonProvider: { defaultJson })
        XCTAssertNoThrow(try store2.restoreUserDictionary(tsvText: backupStr))
    }

    func testSafeZipExtractorDeflateStoredAndSecurityChecks() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-zip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Build a valid deflated ZIP using system `/usr/bin/zip`
        let srcDir = tmpDir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("a 1\nb 2\n".utf8).write(to: srcDir.appendingPathComponent("tokens.txt"))
        try Data(repeating: 0x42, count: 256).write(to: srcDir.appendingPathComponent("silero_vad.onnx"))
        try Data(repeating: 0x7F, count: 512).write(to: srcDir.appendingPathComponent("model.int8.onnx"))

        let zipURL = tmpDir.appendingPathComponent("sensevoice.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = srcDir
        proc.arguments = ["-q", "-9", zipURL.path, "tokens.txt", "silero_vad.onnx", "model.int8.onnx"]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let voiceRoot = tmpDir.appendingPathComponent("voice-models")
        let voiceStore = VoiceModelStore(root: voiceRoot)
        let model = try voiceStore.importArchive(at: zipURL)
        XCTAssertEqual(model.family, "SenseVoice")
        XCTAssertEqual(voiceStore.active()?.id, model.id)

        // Rejects unexpected filenames
        let badSrc = tmpDir.appendingPathComponent("bad")
        try FileManager.default.createDirectory(at: badSrc, withIntermediateDirectories: true)
        try Data("evil".utf8).write(to: badSrc.appendingPathComponent("evil.sh"))
        let badZip = tmpDir.appendingPathComponent("bad.zip")
        let proc2 = Process()
        proc2.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc2.currentDirectoryURL = badSrc
        proc2.arguments = ["-q", badZip.path, "evil.sh"]
        try proc2.run()
        proc2.waitUntilExit()
        XCTAssertThrowsError(try voiceStore.importArchive(at: badZip))
    }

    func testCoordinatorAndLayoutEngineParity() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("migala-coord-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var renderedPanel = ""
        var renderedState = KeyboardUiState()
        let renderExpectation = expectation(description: "Coordinator commit rendered")
        var checkCommit = false

        let coord = InputSessionCoordinator(
            engineFactory: {
                MigalaCoreBridge(dictPath: self.sysDictPath, userDictPath: tmpDir.appendingPathComponent("u.db").path)
            },
            postToMain: { block in block() },
            onRender: { p, s in
                renderedPanel = p
                renderedState = s
                if checkCommit && !s.composition.active && !s.predictions.isEmpty {
                    renderExpectation.fulfill()
                    checkCommit = false
                }
            }
        )

        let editor = MockEditor(route: EditorRoute(panel: MigalaPanels.chinese, enterLabel: "发送"))
        coord.start(editor: editor, needsInputModeSwitchKey: true, clipboardSnippet: "123456")
        XCTAssertEqual(renderedPanel, MigalaPanels.chinese)
        XCTAssertEqual(renderedState.clipboardSuggestion, "123456")

        // Paired brackets move cursor inside pair (`“|”`)
        coord.accept(.text("“”", cursorInsidePair: true))
        XCTAssertEqual(editor.before, "“")
        XCTAssertEqual(editor.after, "”")
        editor.before = ""
        editor.after = ""

        // T9 typing + Spacebar commits top candidate
        for d in [8, 1, 4, 6] { coord.accept(.digit(d)) }
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertTrue(renderedState.composition.active)

        let engine = KeyboardLayoutEngine()
        let t9Keys = engine.build(
            panel: renderedPanel,
            width: 390,
            height: 266,
            state: renderedState,
            preeditSlotWidths: [44, 44],
            candidateWidth: { CGFloat($0.count * 18 + 24) }
        )
        // Dynamic Chinese return key becomes `确定` while composing, and 9-key T9 candidates get full 50pt height!
        XCTAssertEqual(t9Keys.first(where: { $0.control == "return_key" })?.label, "确定")
        XCTAssertFalse(t9Keys.contains(where: { $0.control.hasPrefix("preedit_slot_") }))
        let firstT9Cand = t9Keys.first(where: { if case .select = $0.action { return true }; return false })
        XCTAssertEqual(firstT9Cand?.bounds.minY, 0)
        XCTAssertEqual(firstT9Cand?.bounds.height, 50)

        checkCommit = true
        coord.accept(.text(" ")) // Spacebar commits top candidate `中国`
        wait(for: [renderExpectation], timeout: 2.0)
        XCTAssertEqual(editor.before, "中国")

        let predKeys = engine.build(
            panel: renderedPanel,
            width: 390,
            height: 266,
            state: renderedState,
            candidateWidth: { CGFloat($0.count * 18 + 24) }
        )
        XCTAssertFalse(predKeys.contains(where: { $0.control == "mode_icon" }))
        let firstPred = predKeys.first(where: { if case .selectPrediction = $0.action { return true }; return false })
        XCTAssertEqual(firstPred?.bounds.minX, 4)

        var voiceState = renderedState
        voiceState.voiceStatus = "正在录音…"
        voiceState.voiceRecording = true
        let voiceKeys = engine.build(panel: renderedPanel, width: 390, height: 266, state: voiceState, candidateWidth: { _ in 60 })
        XCTAssertFalse(voiceKeys.contains(where: { $0.control == "tool_settings" }))
        XCTAssertEqual(voiceKeys.first(where: { $0.control == "voice_panel_primary" })?.bounds.height, 66)

        // Secure password editor disables Chinese, clipboard, and voice!
        let passwordEditor = MockEditor(route: EditorRoute(panel: MigalaPanels.english, enterLabel: "完成", allowChinese: false, allowLearning: false, privateInput: true))
        coord.start(editor: passwordEditor, clipboardSnippet: "secret")
        XCTAssertFalse(renderedState.allowChinese)
        XCTAssertNil(renderedState.clipboardSuggestion)
        XCTAssertFalse(coord.permitsVoice)

        let pwKeys = engine.build(panel: renderedPanel, width: 390, height: 266, state: renderedState, candidateWidth: { _ in 60 })
        XCTAssertNil(pwKeys.first(where: { $0.control == "toolbar_mic" }))
    }
}
