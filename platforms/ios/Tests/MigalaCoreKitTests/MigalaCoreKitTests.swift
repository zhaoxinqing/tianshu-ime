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
    var exposesContext = true
    var documentIdentifier: UUID? = UUID()
    var willInsert: ((String) -> String)?
    var didInsert: (() -> Void)?

    init(route: EditorRoute = EditorRoute()) {
        self.route = route
    }

    func documentContextBeforeInput() -> String? { exposesContext ? before : nil }
    func documentContextAfterInput() -> String? { after }
    func selectedText() -> String? { selection }

    func insertText(_ text: String) {
        before += willInsert?(text) ?? text
        didInsert?()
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

private final class EditorCallbackQueue {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var callbacks: [() -> Void] = []

    func post(_ callback: @escaping () -> Void) {
        lock.lock()
        callbacks.append(callback)
        lock.unlock()
        ready.signal()
    }

    func take() throws -> () -> Void {
        _ = try XCTUnwrap(ready.wait(timeout: .now() + 3) == .success ? true : nil, "Expected an engine callback")
        lock.lock()
        defer { lock.unlock() }
        return callbacks.removeFirst()
    }
}

private final class TailReranker: InputSessionReranking {
    private let afterInsert: Bool

    init(afterInsert: Bool) {
        self.afterInsert = afterInsert
    }

    func isModelReady() -> Bool { true }
    func cancelPending() {}

    func rerankWithSyncWindow(
        committedContext: String,
        composition: Composition,
        syncBudgetMs: Int,
        onAsyncLate: @escaping @Sendable (Int64, NeuralRerankerSession.RerankOutcome) -> Void
    ) -> NeuralRerankerSession.RerankOutcome? {
        // Exactly the last 48 Swift Characters: keep 16 older characters, 31 newer ones and the prefix.
        guard committedContext == String(repeating: "乙", count: 16) + String(repeating: "甲", count: 31) + "中",
              composition.digits == [4, 6],
              composition.candidates.count >= 2 else { return nil }
        var candidates = composition.candidates
        candidates.swapAt(0, 1)
        let outcome = NeuralRerankerSession.RerankOutcome(
            candidates: candidates, pinyinChoices: composition.pinyinChoices, promoted: true
        )
        if afterInsert {
            // Simulate an outcome delivered immediately after the sync window expired.
            onAsyncLate(1, outcome)
            return nil
        }
        return outcome
    }

    func predictWithSyncWindow(
        committedContext: String,
        seeds: [String],
        limit: Int,
        syncBudgetMs: Int,
        onAsyncLate: @escaping @Sendable (Int64, NeuralRerankerSession.PredictionOutcome) -> Void
    ) -> NeuralRerankerSession.PredictionOutcome? { nil }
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

    func testToolbarKeepsWorkingControlsWithoutSettingsButton() throws {
        let layout = KeyboardLayoutEngine()
        var state = KeyboardUiState()
        state.needsInputModeSwitchKey = true
        state.aiModelActive = true

        for panel in [MigalaPanels.chinese, MigalaPanels.fullPinyin, MigalaPanels.english] {
            let keys = layout.build(panel: panel, width: 390, height: 266, state: state, candidateWidth: { _ in 60 })
            let toolbar = keys.filter { $0.bounds.maxY <= KeyboardLayoutEngine.defaultHeaderPt }
            XCTAssertFalse(toolbar.contains { $0.control == "tool_settings" || $0.action == .openSettings })
            let badge = try XCTUnwrap(toolbar.first { $0.control == "ai_badge" })
            XCTAssertNil(badge.action)
            for (control, action): (String, KeyboardAction) in [
                ("globe_switch", .nextInputMode),
                ("mode_icon", .togglePinyin),
                ("toolbar_mic", .voice),
                ("tool_one_handed", .setOneHanded(state.settings.oneHanded.next())),
                ("tool_edit", .switchPanel(MigalaPanels.edit)),
                ("tool_phrases", .switchPanel(MigalaPanels.phrases)),
                ("tool_dismiss", .dismissKeyboard),
            ] {
                let key = try XCTUnwrap(toolbar.first { $0.control == control })
                XCTAssertEqual(key.action, action)
                XCTAssertFalse(key.bounds.intersects(badge.bounds))
            }
            let spacebar = try XCTUnwrap(keys.first { $0.control == "space_key" })
            XCTAssertEqual(spacebar.gesture, .cursorAndSpaceVoice)
        }

        let phraseKeys = layout.build(panel: MigalaPanels.phrases, width: 390, height: 266, state: state, candidateWidth: { _ in 60 })
        XCTAssertTrue(phraseKeys.contains { $0.label == "管理短语…" && $0.action == .openSettings })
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

    func testIdleBackspaceRestoresBigramContextBeforeRetyping() throws {
        let coord = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: self.sysDictPath, userDictPath: ":memory:") },
            onRender: { _, _ in }
        )
        let editor = MockEditor()
        editor.before = "在社会，"
        coord.start(editor: editor)
        editor.exposesContext = false // Some document proxies cannot read the left context after a deletion.
        coord.accept(.backspace)
        XCTAssertEqual(editor.before, "在社会")

        let retyped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            coord.state.composition.digits == [4, 1, 9, 6]
        }, object: nil)
        for digit in [4, 1, 9, 6] { coord.accept(.digit(digit)) }
        wait(for: [retyped], timeout: 3)
        XCTAssertEqual(coord.state.composition.candidates.first?.text, "工作")

        let composingBackspace = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            coord.state.composition.digits == [4, 1, 9]
        }, object: nil)
        coord.accept(.backspace)
        wait(for: [composingBackspace], timeout: 3)
        XCTAssertEqual(editor.before, "在社会", "Composing backspace must not delete editor text")
    }

    func testPartialSelectionReranksTailWithinSyncWindow() throws {
        try verifyPartialSelectionRerank(afterInsert: false)
    }

    func testPartialSelectionAppliesLateRerankAfterInsertingPrefix() throws {
        try verifyPartialSelectionRerank(afterInsert: true)
    }

    private func verifyPartialSelectionRerank(afterInsert: Bool) throws {
        let editor = MockEditor()
        let initialText = String(repeating: "乙", count: 17) + String(repeating: "甲", count: 31)
        editor.before = initialText
        let ready = expectation(description: "Prefix candidate available")
        let promoted = expectation(description: "Only the active tail is reranked")
        var prefix: (offset: Int, element: Candidate)?
        var tailPromotion: Candidate?
        let coord = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: self.sysDictPath, userDictPath: ":memory:") },
            sessionReranker: TailReranker(afterInsert: afterInsert),
            postToMain: { block in DispatchQueue.main.async(execute: block) },
            onRender: { _, state in
                if prefix == nil, state.composition.digits == [8, 1, 4, 6],
                   let found = state.composition.candidates.enumerated().first(where: {
                       $0.element.text == "中" && $0.element.consumedSyllables == 1
                   }) {
                    prefix = found
                    ready.fulfill()
                }
                if tailPromotion == nil, state.composition.digits == [4, 6], let text = state.aiPromotedText {
                    XCTAssertEqual(editor.before, initialText + "中")
                    XCTAssertEqual(state.composition.candidates.first?.text, text)
                    tailPromotion = state.composition.candidates.first
                    promoted.fulfill()
                }
            }
        )
        coord.start(editor: editor)
        for digit in [8, 1, 4, 6] { coord.accept(.digit(digit)) }
        wait(for: [ready], timeout: 3)
        let selected = try XCTUnwrap(prefix)
        coord.accept(.select(index: selected.offset, candidate: selected.element))
        wait(for: [promoted], timeout: 3)

        let promotedTail = try XCTUnwrap(tailPromotion)
        let committed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !coord.state.composition.active
        }, object: nil)
        coord.accept(.text(" "))
        wait(for: [committed], timeout: 3)
        XCTAssertEqual(editor.before, initialText + "中" + promotedTail.text, "Reordered UI index must resolve to the native candidate")
    }

    private func withCandidateEditor(
        route: EditorRoute = EditorRoute(),
        _ test: (InputSessionCoordinator, MockEditor, EditorCallbackQueue, @escaping () -> String) throws -> Void
    ) throws {
        let userDB = FileManager.default.temporaryDirectory.appendingPathComponent("migala-commit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: userDB) }
        let query = try XCTUnwrap(MigalaCoreBridge(dictPath: sysDictPath, userDictPath: userDB.path))
        let editor = MockEditor(route: route)
        let callbacks = EditorCallbackQueue()
        let coord = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: self.sysDictPath, userDictPath: userDB.path) },
            postToMain: callbacks.post,
            onRender: { _, _ in }
        )
        coord.start(editor: editor)
        try test(coord, editor, callbacks) {
            guard let tsv = query.exportUserDictTsv() else {
                XCTFail("Could not read the persisted user dictionary")
                return ""
            }
            return tsv
        }
    }

    private func typeCode(_ code: String, into coord: InputSessionCoordinator, callbacks: EditorCallbackQueue) throws {
        for key in code {
            coord.accept(.digit(try XCTUnwrap(key.wholeNumberValue)))
            try callbacks.take()()
        }
    }

    func testCodeBucketNeedsTrustedPredecessorAndOnlyReorders() throws {
        func baseline(_ context: String?) throws -> [Composition] {
            let bridge = try XCTUnwrap(MigalaCoreBridge(dictPath: sysDictPath, userDictPath: ":memory:"))
            XCTAssertTrue(bridge.setContext(context))
            return try "9495".map { key in
                XCTAssertTrue(bridge.inputKeyDeferred(key))
                return try XCTUnwrap(bridge.snapshot()).composition
            }
        }

        let empty = try baseline(nil)
        let trusted = try baseline("我")
        let boundary = try baseline("我，")
        let callbacks = EditorCallbackQueue()
        let coord = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: self.sysDictPath, userDictPath: ":memory:") },
            postToMain: callbacks.post,
            onRender: { _, _ in }
        )
        let editor = MockEditor()
        func snapshots() throws -> [Composition] {
            try "9495".map { key in
                try typeCode(String(key), into: coord, callbacks: callbacks)
                return coord.state.composition
            }
        }

        editor.before = "我"
        coord.start(editor: editor)
        let calibrated = try snapshots()
        XCTAssertNotEqual(calibrated.last?.candidates, trusted.last?.candidates, "Fixture must really promote a candidate")
        for (on, off) in zip(calibrated, trusted) {
            XCTAssertEqual(on.candidates.count, off.candidates.count)
            XCTAssertTrue(on.candidates.allSatisfy(off.candidates.contains))
            XCTAssertEqual(on.pinyinChoices, off.pinyinChoices)
            XCTAssertEqual(on.preedit, off.preedit)
        }

        // Reuse the same native engine: stale or banned contexts must not leak.
        editor.documentIdentifier = UUID()
        coord.textDidChangeExternally()
        try callbacks.take()()
        XCTAssertEqual(coord.state.composition, try XCTUnwrap(trusted.last))

        for route in [EditorRoute(allowLearning: false), EditorRoute(privateInput: true)] {
            editor.route = route
            coord.start(editor: editor)
            XCTAssertEqual(try snapshots(), empty)
        }
        editor.route = EditorRoute()
        editor.exposesContext = false
        coord.start(editor: editor)
        XCTAssertEqual(try snapshots(), empty)
        editor.exposesContext = true
        editor.selection = "范围"
        coord.start(editor: editor)
        XCTAssertEqual(try snapshots(), trusted)
        editor.selection = nil
        editor.before = "我，"
        coord.start(editor: editor)
        XCTAssertEqual(try snapshots(), boundary)
        editor.before = ""
        coord.start(editor: editor)
        XCTAssertEqual(try snapshots(), empty)
    }

    func testCodeBucketReanchorsOnlyAfterCandidateReadback() throws {
        let bridge = try XCTUnwrap(MigalaCoreBridge(dictPath: sysDictPath, userDictPath: ":memory:"))
        XCTAssertTrue(bridge.setContext("我"))
        for key in "9495" { XCTAssertTrue(bridge.inputKeyDeferred(key)) }
        let uncalibrated = try XCTUnwrap(bridge.snapshot()).composition

        for readableAfter in [true, false] {
            try withCandidateEditor { coord, editor, callbacks, rows in
                let empty = rows()
                try typeCode("96", into: coord, callbacks: callbacks)
                let candidates = coord.state.composition.candidates
                let wo = try XCTUnwrap(candidates.firstIndex { $0.text == "我" })
                if !readableAfter { editor.didInsert = { [weak editor] in editor?.exposesContext = false } }
                coord.accept(.select(index: wo, candidate: candidates[wo]))
                let deliverCommit = try callbacks.take()
                XCTAssertEqual(rows(), empty)
                for value in [9, 4, 9, 5] { coord.accept(.digit(value)) }
                deliverCommit()
                for _ in 0..<4 { try callbacks.take()() }
                XCTAssertEqual(editor.before, "我")
                if readableAfter {
                    XCTAssertNotEqual(coord.state.composition.candidates.first, uncalibrated.candidates.first)
                } else {
                    XCTAssertEqual(coord.state.composition, uncalibrated)
                    XCTAssertEqual(rows(), empty)
                }
            }
        }
    }

    func testCandidateLearningOnlyAfterReadbackAndDistinguishesDefaultFromCorrection() throws {
        try withCandidateEditor { coord, editor, callbacks, rows in
            let empty = rows()
            editor.willInsert = { text in
                XCTAssertEqual(rows(), empty, "No write may precede insertText")
                return text
            }
            try typeCode("4694", into: coord, callbacks: callbacks)
            XCTAssertEqual(coord.state.composition.candidates.first?.text, "回忆")
            coord.accept(.text(" "))
            let finishCommit = try callbacks.take()
            XCTAssertEqual(rows(), empty, "Deferred native selection must not learn")
            finishCommit()
            XCTAssertEqual(editor.before, "回忆")
            editor.willInsert = nil

            try typeCode("4694", into: coord, callbacks: callbacks)
            XCTAssertTrue(rows().contains("回忆\thui yi\t1\t"))
            let top = try XCTUnwrap(coord.state.composition.candidates.first)
            XCTAssertEqual(top.text, "回忆")
            coord.accept(.select(index: 0, candidate: top))
            try callbacks.take()()
            try typeCode("4694", into: coord, callbacks: callbacks)
            XCTAssertTrue(rows().contains("回忆\thui yi\t1\t"), "Accepting the default again does not strengthen it")

            let choices = coord.state.composition.candidates
            let idx = try XCTUnwrap(choices.firstIndex { $0.text == "会议" })
            XCTAssertGreaterThan(idx, 0)
            coord.accept(.select(index: idx, candidate: choices[idx]))
            try callbacks.take()()
            try typeCode("4694", into: coord, callbacks: callbacks)
            XCTAssertEqual(editor.before, "回忆回忆会议")
            XCTAssertTrue(rows().contains("会议\thui yi\t8\t"))
        }
    }

    func testCandidateLearningReachesNextQueuedSameCodeComposition() throws {
        try withCandidateEditor { coord, editor, callbacks, rows in
            let empty = rows()
            try typeCode("4694", into: coord, callbacks: callbacks)
            let choices = coord.state.composition.candidates
            let correction = try XCTUnwrap(choices.firstIndex { $0.text == "会议" })
            XCTAssertGreaterThan(correction, 0)
            XCTAssertFalse(choices[correction].userBoosted)

            coord.accept(.select(index: correction, candidate: choices[correction]))
            let finishCommit = try callbacks.take()
            let sameCode = [4, 6, 9, 4]
            // Queue the entire next word while the first editor callback is still held.
            for digit in sameCode { coord.accept(.digit(digit)) }
            XCTAssertEqual(editor.before, "")
            XCTAssertEqual(rows(), empty)
            finishCommit()
            for _ in sameCode { try callbacks.take()() }

            XCTAssertEqual(editor.before, "会议")
            XCTAssertEqual(coord.state.composition.digits, sameCode)
            let nextChoices = coord.state.composition.candidates
            let justLearned = try XCTUnwrap(nextChoices.first { $0.text == "会议" })
            XCTAssertTrue(justLearned.userBoosted, "The next decode must see the learning, not just a later database read")
            XCTAssertTrue(rows().contains("会议\thui yi\t8\t"))

            let other = try XCTUnwrap(nextChoices.firstIndex { $0.text == "回忆" })
            coord.accept(.select(index: other, candidate: nextChoices[other]))
            try callbacks.take()()
            XCTAssertEqual(editor.before, "会议回忆")
        }
    }

    func testCandidateLearningRejectsPrivateRoutesAndUnconfirmedInserts() throws {
        for route in [EditorRoute(allowLearning: false), EditorRoute(allowLearning: true, privateInput: true)] {
            try withCandidateEditor(route: route) { coord, editor, callbacks, rows in
                let empty = rows()
                try typeCode("4694", into: coord, callbacks: callbacks)
                let candidate = try XCTUnwrap(coord.state.composition.candidates.first)
                coord.accept(.pin(candidate))
                coord.accept(.block(candidate))
                coord.accept(.select(index: 0, candidate: candidate))
                try callbacks.take()()
                XCTAssertEqual(editor.before, candidate.text)
                try typeCode("4694", into: coord, callbacks: callbacks)
                XCTAssertEqual(rows(), empty)
            }
        }
        for length in [0, 1, 2] {
            try withCandidateEditor { coord, editor, callbacks, rows in
                let empty = rows()
                editor.exposesContext = length < 2 // exact dispatch without readable context still cannot learn
                editor.willInsert = { String($0.prefix(length)) }
                try typeCode("4694", into: coord, callbacks: callbacks)
                coord.accept(.text(" "))
                try callbacks.take()()
                XCTAssertEqual(editor.before, String("回忆".prefix(length)))
                try typeCode("4694", into: coord, callbacks: callbacks)
                XCTAssertEqual(rows(), empty)
            }
        }
    }

    func testCandidateLearningIgnoresLateAndReentrantCommitCallbacks() throws {
        for cancellation in ["clear", "new document", "external edit", "privacy downgrade", "reentrant"] {
            try withCandidateEditor { coord, editor, callbacks, rows in
                let empty = rows()
                try typeCode("4694", into: coord, callbacks: callbacks)
                if cancellation == "reentrant" {
                    // Even exact readback is insufficient if insertion reentered and invalidated the revision.
                    editor.didInsert = { coord.accept(.clear) }
                }
                coord.accept(.text(" "))
                let lateCommit = try callbacks.take()
                switch cancellation {
                case "clear": coord.accept(.clear)
                case "new document": editor.documentIdentifier = UUID()
                case "privacy downgrade": editor.route = EditorRoute(allowLearning: false)
                case "external edit":
                    editor.before = "外部输入"
                    coord.textDidChangeExternally()
                default: break
                }
                lateCommit()
                editor.didInsert = nil
                XCTAssertEqual(editor.before, cancellation == "external edit" ? "外部输入" : cancellation == "reentrant" ? "回忆" : "")
                try typeCode("4694", into: coord, callbacks: callbacks)
                XCTAssertEqual(rows(), empty, cancellation)
            }
        }
    }

    func testCandidateLearningTracksCorrectionAcrossConfirmedSegments() throws {
        try withCandidateEditor { coord, editor, callbacks, rows in
            let empty = rows()
            try typeCode("8146", into: coord, callbacks: callbacks)
            let choices = coord.state.composition.candidates
            let prefix = try XCTUnwrap(choices.firstIndex { $0.text == "中" && $0.consumedSyllables == 1 })
            coord.accept(.select(index: prefix, candidate: choices[prefix]))
            try callbacks.take()()
            XCTAssertEqual(editor.before, "中")
            XCTAssertEqual(rows(), empty, "A confirmed prefix is not a completed phrase")
            let tail = try XCTUnwrap(coord.state.composition.candidates.first)
            coord.accept(.text(" "))
            try callbacks.take()()
            try typeCode("8146", into: coord, callbacks: callbacks)
            XCTAssertEqual(editor.before, "中" + tail.text)
            XCTAssertTrue(rows().contains("中\(tail.text)\tzhong \(tail.pinyin)\t8\t"), "Explicit prefix correction survives default tail acceptance")
        }
    }

    func testCandidateLearningSkipsUnconfirmedPrefixEvenAfterConfirmedTail() throws {
        try withCandidateEditor { coord, editor, callbacks, rows in
            let empty = rows()
            try typeCode("8146", into: coord, callbacks: callbacks)
            let choices = coord.state.composition.candidates
            let prefix = try XCTUnwrap(choices.firstIndex { $0.text == "中" && $0.consumedSyllables == 1 })
            editor.exposesContext = false
            coord.accept(.select(index: prefix, candidate: choices[prefix]))
            try callbacks.take()()
            XCTAssertEqual(editor.before, "中")
            editor.exposesContext = true
            let tail = try XCTUnwrap(coord.state.composition.candidates.first)
            coord.accept(.text(" "))
            try callbacks.take()()
            try typeCode("8146", into: coord, callbacks: callbacks)
            XCTAssertEqual(editor.before, "中" + tail.text)
            XCTAssertEqual(rows(), empty)
        }
    }

    func testCandidateLayoutKeepsExpansionAndGridHitAreasAtPhoneWidths() throws {
        let layout = KeyboardLayoutEngine()
        var state = KeyboardUiState()
        state.composition = Composition(digits: [8, 1, 4, 6], candidates: (0..<10).map { _ in
            Candidate(text: "中国", pinyin: "zhong guo", kind: .word, consumedSyllables: 2)
        })
        let measure: (String) -> CGFloat = { 17.5 * CGFloat($0.count) + 22 }
        for width: CGFloat in [320, 375, 390] {
            let collapsed = layout.build(panel: MigalaPanels.chinese, width: width, height: 266, state: state, candidateWidth: measure)
            let toggle = try XCTUnwrap(collapsed.first { $0.control == "expand" })
            XCTAssertEqual(toggle.label, "∨")
            XCTAssertEqual(toggle.bounds, CGRect(x: width - 42, y: 0, width: 42, height: 50))
            let candidates = collapsed.filter { $0.gesture == .stripScroll }
            XCTAssertTrue(candidates.allSatisfy { $0.bounds.height == 50 && $0.clip?.maxX == toggle.bounds.minX })
            XCTAssertEqual(candidates.filter { $0.clip?.contains($0.bounds) == true }.count, Int((width - 42) / 57))
            let expanded = layout.build(panel: MigalaPanels.chinese, width: width, height: 266, state: state, expanded: true, candidateWidth: measure)
            XCTAssertEqual(expanded.first { $0.control == "expand" }?.bounds, toggle.bounds)
            let eighth = try XCTUnwrap(expanded.first {
                guard case .select(let index, _) = $0.action else { return false }
                return index == 7 && $0.gesture == .gridScroll
            })
            XCTAssertGreaterThanOrEqual(eighth.bounds.width, 76)
            XCTAssertGreaterThanOrEqual(eighth.bounds.height, 42)
            XCTAssertTrue(eighth.clip?.contains(eighth.bounds) == true)
        }
    }

    func testCandidateModeSwitchToT9Quanpin() throws {
        try withCandidateEditor { coord, editor, callbacks, _ in
            coord.accept(.togglePinyin)
            XCTAssertEqual(coord.state.settings.chineseMode, .t9Quanpin)
            XCTAssertEqual(coord.panel, MigalaPanels.chinese)
            try typeCode("94664486", into: coord, callbacks: callbacks)
            let candidates = coord.state.composition.candidates
            let index = try XCTUnwrap(candidates.firstIndex { $0.text == "中国" })
            coord.accept(.select(index: index, candidate: candidates[index]))
            try callbacks.take()()
            XCTAssertEqual(editor.before, "中国")
        }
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

        func waitUntil(timeout: TimeInterval = 2.5, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        // T9 typing + Spacebar commits top candidate
        for d in [8, 1, 4, 6] { coord.accept(.digit(d)) }
        waitUntil { renderedState.composition.active && !renderedState.composition.candidates.isEmpty }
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
        // Dynamic Chinese return key becomes `确定` while composing, with visual-only 14pt preedit strip + full 50pt candidate hit-boxes!
        XCTAssertEqual(t9Keys.first(where: { $0.control == "return_key" })?.label, "确定")
        XCTAssertFalse(t9Keys.contains(where: { $0.control.hasPrefix("preedit_slot_") }))
        let firstT9Cand = t9Keys.first(where: { if case .select = $0.action { return true }; return false })
        XCTAssertEqual(firstT9Cand?.bounds.minY, 0)
        XCTAssertEqual(firstT9Cand?.bounds.height, 50)

        // Verify candidate selection resolves native index by Candidate identity even if UI index was shifted by AI reranker!
        if let tongGuo = renderedState.composition.candidates.first(where: { $0.text != "中国" && $0.consumedSyllables == 2 }) {
            coord.accept(.select(index: 0, candidate: tongGuo))
            waitUntil { editor.before == tongGuo.text && !renderedState.composition.active }
            XCTAssertEqual(editor.before, tongGuo.text)
            editor.before = ""
            for d in [8, 1, 4, 6] { coord.accept(.digit(d)) }
            waitUntil { renderedState.composition.active && !renderedState.composition.candidates.isEmpty }
        }

        // Unified bottom-row horizontal zones across T9 Chinese, 26-key Chinese, and 26-key English
        let idleState = KeyboardUiState()
        let idleT9 = engine.build(panel: MigalaPanels.chinese, width: 390, height: 266, state: idleState, candidateWidth: { _ in 60 })
        let idleQwertyCn = engine.build(panel: MigalaPanels.fullPinyin, width: 390, height: 266, state: idleState, candidateWidth: { _ in 60 })
        let idleEn = engine.build(panel: MigalaPanels.english, width: 390, height: 266, state: idleState, candidateWidth: { _ in 60 })
        for label in ["123", "符", "中 / 英"] {
            let b1 = try XCTUnwrap(idleT9.first(where: { $0.label == label })?.bounds)
            let b2 = try XCTUnwrap(idleQwertyCn.first(where: { $0.label == label })?.bounds)
            let b3 = try XCTUnwrap(idleEn.first(where: { $0.label == label })?.bounds)
            XCTAssertEqual(b1.minX, b2.minX, accuracy: 0.01)
            XCTAssertEqual(b2.minX, b3.minX, accuracy: 0.01)
            XCTAssertEqual(b1.width, b2.width, accuracy: 0.01)
            XCTAssertEqual(b2.width, b3.width, accuracy: 0.01)
        }

        let displayedDefault = try XCTUnwrap(renderedState.composition.candidates.first?.text)
        checkCommit = true
        coord.accept(.text(" ")) // Spacebar accepts the displayed default, which can be personalized.
        wait(for: [renderExpectation], timeout: 2.0)
        XCTAssertEqual(editor.before, displayedDefault)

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

        // Offline English word prediction, contraction mapping (`dont -> don't`), and prefix replacement
        editor.before = ""
        coord.accept(.switchPanel(MigalaPanels.english))
        XCTAssertEqual(renderedPanel, MigalaPanels.english)
        for ch in ["d", "o", "n", "t"] {
            coord.accept(.text(ch))
        }
        waitUntil { editor.before == "dont" && renderedState.composition.candidates.contains(where: { $0.text == "don't" }) }
        XCTAssertEqual(editor.before, "dont")
        XCTAssertEqual(renderedState.composition.candidates.first?.text, "dont")
        let dontIdx = try XCTUnwrap(renderedState.composition.candidates.firstIndex(where: { $0.text == "don't" }))
        coord.accept(.select(index: dontIdx, candidate: renderedState.composition.candidates[dontIdx]))
        XCTAssertEqual(editor.before, "don't")
        XCTAssertFalse(renderedState.composition.active)

        var voiceState = renderedState
        voiceState.voiceStatus = "正在录音…"
        voiceState.voiceRecording = true
        let voiceKeys = engine.build(panel: renderedPanel, width: 390, height: 266, state: voiceState, candidateWidth: { _ in 60 })
        XCTAssertFalse(voiceKeys.contains(where: { $0.control == "tool_settings" }))
        XCTAssertEqual(voiceKeys.first(where: { $0.control == "voice_panel_primary" })?.bounds.height, 66)

        // Secure password editor disables Chinese, clipboard, voice, and English word suggestions!
        let passwordEditor = MockEditor(route: EditorRoute(panel: MigalaPanels.english, enterLabel: "完成", allowChinese: false, allowLearning: false, privateInput: true))
        coord.start(editor: passwordEditor, clipboardSnippet: "secret")
        XCTAssertFalse(renderedState.allowChinese)
        XCTAssertNil(renderedState.clipboardSuggestion)
        XCTAssertFalse(coord.permitsVoice)
        for ch in ["p", "a", "s", "s"] { coord.accept(.text(ch)) }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertFalse(renderedState.composition.active)
        XCTAssertTrue(renderedState.composition.candidates.isEmpty)

        let pwKeys = engine.build(panel: renderedPanel, width: 390, height: 266, state: renderedState, candidateWidth: { _ in 60 })
        XCTAssertNil(pwKeys.first(where: { $0.control == "toolbar_mic" }))
    }
}
