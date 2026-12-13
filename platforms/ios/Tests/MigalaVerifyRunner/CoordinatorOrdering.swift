import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

private final class ControlledMainQueue {
    private let lock = NSLock()
    private var blocks: [() -> Void] = []

    var count: Int { lock.withLock { blocks.count } }

    func append(_ block: @escaping () -> Void) {
        lock.withLock { blocks.append(block) }
    }

    @discardableResult
    func runNext() -> Bool {
        let block = lock.withLock { blocks.isEmpty ? nil : blocks.removeFirst() }
        block?()
        return block != nil
    }
}

private final class OrderingHarness {
    let main = ControlledMainQueue()
    let worker = DispatchQueue(label: "org.zacard.migalaime.verify-controlled-worker")
    let editor: VerifyMockEditor
    let coordinator: InputSessionCoordinator
    let directory: URL
    let dictionaryPath: String

    init(mode: MigalaInputMode, allowLearning: Bool = true) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dictionaryPath = directory.appendingPathComponent("user.tsv").path
        editor = VerifyMockEditor(route: EditorRoute(allowLearning: allowLearning))
        editor.before = "已有"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dictionary = root.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
        let path = dictionaryPath
        let mainQueue = main
        coordinator = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: dictionary, userDictPath: path) },
            worker: worker, postToMain: { mainQueue.append($0) }, onRender: { _, _ in })
        coordinator.applySettings(KeyboardSettings(chineseMode: mode, neuralRerankEnabled: false,
                                                   nextWordPredictionEnabled: false))
        coordinator.start(editor: editor)
        pump()
    }

    deinit {
        coordinator.finish()
        worker.sync {}
        while main.runNext() {}
        try? FileManager.default.removeItem(at: directory)
    }

    func pump() {
        for _ in 0..<200 {
            worker.sync {}
            if !main.runNext() { return }
        }
        verify(false, "Coordinator action queue did not settle")
    }

    func input(_ code: String) {
        for key in code {
            if coordinator.state.settings.chineseMode == .t9Shuangpin {
                coordinator.accept(.digit(Int(String(key))!))
            } else {
                coordinator.accept(.pinyin(key))
            }
        }
    }

    func hold(_ workerHeld: Bool, _ actions: () -> Void) {
        if workerHeld { worker.suspend() }
        actions()
        if workerHeld { worker.resume() }
        pump()
    }

    func choose(_ text: String? = nil) -> String {
        let candidates = coordinator.state.composition.candidates
        let index = text.flatMap { word in candidates.firstIndex { $0.text == word } } ?? 0
        verify(!candidates.isEmpty, "Expected visible candidate for selection")
        let candidate = candidates[index]
        coordinator.accept(.select(index: index, candidate: candidate))
        return candidate.text
    }
}

func verifyCoordinatorOrdering() {
    verifySessionBoundaries()
    let profiles: [(MigalaInputMode, String)] = [
        (.xiaohe, "mktm"), (.ziranma, "mytm"), (.microsoft, "m;tm"),
        (.sogou, "m;tm"), (.smartABC, "mytw"), (.jiajia, "mqtj"),
    ]
    var cases = 0
    for (mode, code) in profiles {
        for workerHeld in [false, true] {
            for target in [MigalaPanels.english, MigalaPanels.number, MigalaPanels.symbols] {
                let harness = OrderingHarness(mode: mode)
                harness.hold(workerHeld) {
                    harness.input("m")
                    if !workerHeld {
                        harness.worker.sync {}
                        verify(harness.main.count > 0 && !harness.coordinator.state.composition.active,
                               "Hold actual first-key result before main delivery")
                    }
                    harness.coordinator.accept(.switchPanel(target))
                    harness.coordinator.accept(.text("1"))
                }
                verify(harness.coordinator.panel == target && !harness.coordinator.state.composition.active,
                       "Pending first key cannot survive panel switch \(mode) \(target)")
                verify(harness.editor.before == "已有1" && harness.editor.deletionCount == 0,
                       "Panel switch preserves editor text and following literal")
                harness.coordinator.accept(.returnPanel)
                harness.pump()
                verify(!harness.coordinator.state.composition.active, "Returning cannot revive old input")
                cases += 1
            }

            let erase = OrderingHarness(mode: mode)
            erase.hold(workerHeld) {
                erase.input("m")
                erase.coordinator.accept(.backspace)
            }
            verify(erase.editor.before == "已有" && erase.editor.deletionCount == 0,
                   "Backspace removes pending first key, preserves existing editor text")
            verify(!erase.coordinator.state.composition.active, "Pending first-key backspace settles empty")
            erase.coordinator.accept(.backspace)
            verify(erase.editor.before == "已" && erase.editor.deletionCount == 1,
                   "Subsequent idle backspace reaches editor once")
            cases += 1

            for action in [KeyboardAction.text(" "), .enter] {
                let harness = OrderingHarness(mode: mode, allowLearning: false)
                let before = MigalaCoreBridge.backupUserDict(path: harness.dictionaryPath)
                harness.hold(workerHeld) {
                    harness.input(code)
                    harness.coordinator.accept(action)
                    harness.coordinator.accept(.switchPanel(MigalaPanels.english))
                    harness.coordinator.accept(.text("!"))
                    harness.coordinator.accept(.backspace)
                }
                verify(harness.editor.before == "已有明天" && harness.editor.inserted == ["明天", "!"],
                       "Burst input, commit, panel switch and editor delete remain ordered \(mode) \(action)")
                verify(harness.editor.deletionCount == 1 && !harness.coordinator.state.composition.active,
                       "Commit and deletion execute exactly once")
                harness.worker.sync {}
                verify(before == MigalaCoreBridge.backupUserDict(path: harness.dictionaryPath),
                       "Queued commit respects no-learning route")
                cases += 1
            }

            for action in [KeyboardAction.text(" "), .enter] {
                let reference = OrderingHarness(mode: mode)
                reference.input("m")
                reference.pump()
                let expected = reference.coordinator.state.composition.candidates.first!.text
                let harness = OrderingHarness(mode: mode)
                harness.hold(workerHeld) {
                    harness.input("m")
                    harness.coordinator.accept(action)
                    harness.coordinator.accept(.switchPanel(MigalaPanels.symbols))
                }
                verify(harness.editor.before == "已有" + expected && harness.editor.inserted == [expected],
                       "Pending incomplete syllable uses Chinese \(action), without literal whitespace")
                verify(!harness.coordinator.state.composition.active, "Incomplete commit leaves no preedit")
                cases += 1
            }

            for transition in 0..<5 {
                let harness = OrderingHarness(mode: mode)
                harness.input(code)
                harness.pump()
                harness.hold(workerHeld) {
                    verify(harness.choose("明天") == "明天", "Independent visible selection")
                    if !workerHeld {
                        harness.worker.sync {}
                        verify(harness.editor.before == "已有" && harness.main.count > 0,
                               "Accepted commit waits for controlled main delivery")
                    }
                    switch transition {
                    case 0: harness.coordinator.accept(.switchPanel(MigalaPanels.english))
                    case 1: harness.coordinator.accept(.switchPanel(MigalaPanels.number))
                    case 2: harness.coordinator.accept(.setMode(.qwertyQuanpin))
                    case 3: harness.coordinator.accept(.togglePinyin)
                    default:
                        harness.coordinator.applySettings(KeyboardSettings(chineseMode: .t9Quanpin))
                    }
                }
                verify(harness.editor.before == "已有明天" && harness.editor.inserted == ["明天"],
                       "Accepted candidate survives transition exactly once \(mode) \(transition)")
                verify(!harness.coordinator.state.composition.active, "Transition cannot restore committed preedit")
                cases += 1
            }

            let partial = OrderingHarness(mode: mode)
            let china = mode == .smartABC ? "asgo" : mode == .jiajia ? "vygo" : "vsgo"
            partial.input(china)
            partial.pump()
            partial.hold(workerHeld) {
                verify(partial.choose("中") == "中", "Select first segment")
                partial.coordinator.accept(.switchPanel(MigalaPanels.symbols))
            }
            verify(partial.editor.before == "已有中" && partial.editor.inserted == ["中"]
                   && !partial.coordinator.state.composition.active, "Partial commit preserved, remaining code cleared")
            cases += 1

            let switched = OrderingHarness(mode: mode)
            switched.hold(workerHeld) {
                switched.input("m")
                switched.coordinator.accept(.setMode(.qwertyQuanpin))
                switched.input("shi")
                switched.coordinator.accept(.enter)
            }
            verify(switched.editor.before == "已有shi" && !switched.coordinator.state.composition.active,
                   "Scheme change orders new full-pinyin input after old code clear")
            cases += 1

            let edits = OrderingHarness(mode: mode)
            edits.input(code)
            edits.pump()
            edits.hold(workerHeld) {
                _ = edits.choose("明天")
                edits.coordinator.accept(.backspace)
                edits.input(code)
                edits.coordinator.accept(.text(" "))
                edits.coordinator.accept(.clear)
            }
            verify(edits.editor.before == "已有明明天" && edits.editor.inserted == ["明天", "明天"]
                   && edits.editor.deletionCount == 1 && !edits.coordinator.state.composition.active,
                   "Accepted selection, delete, new Chinese burst and clear stay ordered")
            edits.pump()
            verify(edits.editor.inserted == ["明天", "明天"], "Repeated drain cannot replay accepted commit")
            cases += 1

            let cycle = OrderingHarness(mode: mode)
            let suite = "org.zacard.migalaime.ordering.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let preferences = ImePreferences(defaults: defaults, notifyDarwin: false)
            preferences.setChineseMode(mode)
            cycle.input(code)
            cycle.pump()
            cycle.hold(workerHeld) {
                _ = cycle.choose("明天")
                for _ in 0..<6 {
                    preferences.cycleChineseMode()
                    cycle.coordinator.applySettings(preferences.settings())
                }
            }
            verify(cycle.coordinator.state.settings.chineseMode == mode && cycle.editor.before == "已有明天"
                   && !cycle.coordinator.state.composition.active, "Production preference cycle preserves accepted commit")
            defaults.removePersistentDomain(forName: suite)
            cases += 1
        }
        print("  ORDERING \(mode): first-key panel/delete/space/Enter, burst, accepted/partial commit, mode/cycle, no-learning PASS")
    }

    for (mode, code, expected) in [(MigalaInputMode.t9Shuangpin, "8146", "中国"), (.qwertyQuanpin, "zhongguo", "中国"),
                                   (.fourteenXiaohe, "CAGO", "中国"), (.fourteenMicrosoft, "MLTM", "明天")] {
        for workerHeld in [false, true] {
            let harness = OrderingHarness(mode: mode, allowLearning: false)
            harness.hold(workerHeld) {
                harness.input(code)
                harness.coordinator.accept(.text(" "))
                harness.coordinator.accept(.switchPanel(MigalaPanels.english))
                harness.coordinator.accept(.text("a"))
                harness.coordinator.accept(.backspace)
            }
            verify(harness.editor.before == "已有" + expected && harness.editor.deletionCount == 1,
                   "Legacy Chinese and English editor actions keep order \(mode)")
            verify(harness.coordinator.state.composition.preedit.isEmpty, "English delete clears suggestion prefix")
            cases += 1
        }
    }

    for restart in [false, true] {
        let harness = OrderingHarness(mode: .xiaohe)
        harness.input("mk")
        harness.pump()
        _ = harness.choose("明")
        harness.worker.sync {}
        harness.coordinator.finish()
        let replacement = VerifyMockEditor()
        replacement.before = "新编辑器"
        if restart {
            harness.coordinator.start(editor: replacement)
            harness.input("vsgo")
            harness.coordinator.accept(.text(" "))
        }
        harness.pump()
        verify(harness.editor.before == "已有" && replacement.before == (restart ? "新编辑器中国" : "新编辑器"),
               "Detached editor commit cannot leak into new session: restart=\(restart), old=\(harness.editor.before), new=\(replacement.before)")
        cases += 1
    }

    let failedWorker = DispatchQueue(label: "org.zacard.migalaime.verify-unavailable-engine")
    let failedMain = ControlledMainQueue()
    let failedEditor = VerifyMockEditor()
    let failed = InputSessionCoordinator(engineFactory: { nil }, worker: failedWorker,
                                        postToMain: { failedMain.append($0) }, onRender: { _, _ in })
    failed.start(editor: failedEditor)
    failed.accept(.digit(8))
    failed.accept(.switchPanel(MigalaPanels.english))
    failed.accept(.text("a"))
    failedWorker.sync {}
    while failedMain.runNext() { failedWorker.sync {} }
    verify(failedEditor.before == "a" && failed.panel == MigalaPanels.english,
           "Unavailable native engine releases action queue")
    failed.finish()
    failedWorker.sync {}
    cases += 1

    let rejected = OrderingHarness(mode: .xiaohe)
    rejected.input("mk")
    rejected.pump()
    rejected.coordinator.accept(.select(index: 0, candidate: Candidate(text: "错", pinyin: "cuo", kind: .character,
                                                                      consumedSyllables: 1)))
    rejected.coordinator.accept(.switchPanel(MigalaPanels.english))
    rejected.coordinator.accept(.text("a"))
    rejected.pump()
    verify(rejected.editor.before == "已有a" && rejected.coordinator.panel == MigalaPanels.english,
           "Rejected stale candidate releases queue without replaying commit")
    cases += 1
    print("CONTROLLED COORDINATOR ORDERING PASSED: \(cases) cases, held worker and held main callbacks")
}

private func verifySessionBoundaries() {
    for (mode, code) in [(MigalaInputMode.t9Shuangpin, "8146"), (.xiaohe, "vsgo"), (.qwertyQuanpin, "zhongguo")] {
        let harness = OrderingHarness(mode: mode)
        harness.input(code)
        harness.pump()
        verify(harness.choose("中") == "中", "Partial candidate exists")
        harness.pump()
        var settings = harness.coordinator.state.settings
        settings.fuzzyFlags ^= 1
        harness.coordinator.applySettings(settings)
        harness.pump()
        harness.coordinator.refreshUserDictionary()
        harness.pump()
        verify(harness.editor.inserted == ["中"] && harness.coordinator.state.composition.active, "Refresh cannot replay a commit")
        let detached = OrderingHarness(mode: mode)
        detached.input(code)
        detached.pump()
        detached.coordinator.accept(.text(" "))
        detached.worker.sync {}
        detached.coordinator.finish()
        detached.pump()
        let backup = MigalaCoreBridge.backupUserDict(path: detached.dictionaryPath)
        verify(backup != nil && backup?.contains("中国") == false && detached.editor.inserted.isEmpty, "Detached editor cannot learn")
    }
    let ranking = OrderingHarness(mode: .t9Shuangpin, allowLearning: false)
    ranking.input("4694")
    ranking.pump()
    let candidates = ranking.coordinator.state.composition.candidates
    let bounds = NeuralRerankerSession.competingSlice(candidates)
    verify(bounds?.start == 0 && bounds?.end == 5, "Five competing whole words")
    let scores = candidates.prefix(5).map { $0.text == "会议" ? Float(0) : Float(-10) }
    let ranked = NeuralRerankerSession.applyScores(candidates: candidates, slots: Array(0..<5), neuralScores: scores)
    verify(ranked.first?.text == "会议" && ranked.dropFirst(5) == candidates.dropFirst(5), "Rust score fusion preserves tail")
    let slots = ranking.coordinator.state.composition.rankingSlots ?? []
    verify(slots.count == 24 && !slots.contains(5), "Full-word slots skip partial selection keys")
    let target = candidates[slots.last!]
    let remoteScores = slots.map { candidates[$0].text == target.text ? Float(0) : Float(-12) }
    let sparse = NeuralRerankerSession.applyScores(candidates: candidates, slots: slots, neuralScores: remoteScores, context: "参加下午的")
    verify(sparse[5] == candidates[5] && Set(sparse.map(\.text)) == Set(candidates.map(\.text)), "Sparse fusion preserves candidate identities")
    let moved = sparse.firstIndex { $0.text == target.text }!
    verify(moved < slots.last!, "Deep candidate promoted")
    ranking.coordinator.accept(.select(index: moved, candidate: sparse[moved]))
    ranking.pump()
    verify(ranking.editor.before == "已有" + target.text, "Moved candidate uses original engine index")
    let keyboard = OrderingHarness(mode: .t9Shuangpin, allowLearning: false)
    keyboard.coordinator.accept(.clear)
    keyboard.pump()
    keyboard.input("181460")
    keyboard.pump()
    verify(keyboard.editor.before == "已有，中国", "Idle one inserts comma, zero commits")
    verify(MigalaCoreBridge.backupUserDict(path: keyboard.dictionaryPath)?.contains("中国") == false, "No learning via digit commit")
    for target in [MigalaPanels.number, MigalaPanels.english] {
        keyboard.editor.route = EditorRoute(panel: target, allowChinese: true)
        keyboard.coordinator.start(editor: keyboard.editor)
        keyboard.pump()
        verify(keyboard.coordinator.panel == target, "Editor panel takes priority")
    }
    keyboard.coordinator.accept(.text("h"))
    keyboard.coordinator.accept(.text("e"))
    keyboard.pump()
    let old = keyboard.coordinator.state.composition.candidates[0]
    keyboard.hold(true) {
        keyboard.coordinator.accept(.text("l"))
        keyboard.coordinator.accept(.select(index: 0, candidate: old))
    }
    verify(keyboard.editor.before.hasSuffix("hel") && keyboard.editor.deletionCount == 0, "Stale completion cannot delete letters")
    let context = OrderingHarness(mode: .xiaohe)
    var settings = context.coordinator.state.settings
    settings.nextWordPredictionEnabled = true
    context.coordinator.applySettings(settings)
    context.input("vsgo")
    context.coordinator.accept(.text(" "))
    context.coordinator.accept(.backspace)
    context.coordinator.accept(.backspace)
    context.coordinator.commitDictation("今天")
    context.pump()
    verify(context.editor.before == "已有今天" && context.coordinator.state.predictions.first == "天气", "Deleted word cannot seed predictions")

    let bus = VoiceIpcBus(ipcDirectory: context.directory)
    let notifications = ControlledMainQueue()
    var received: [String] = []
    let client = KeyboardVoiceClient(ipc: bus, postToMain: { notifications.append($0) }, onUiUpdate: { _ in }, onCommitSegment: { text, _ in received.append(text) })
    client.attachIntentSession(sessionId: "cancelled")
    bus.publishSegment(sessionId: "cancelled", mode: .dictation, text: "不应提交")
    client.cancelActiveSession()
    bus.publishSegment(sessionId: "cancelled", mode: .dictation, text: "迟到")
    bus.publishSegment(sessionId: "other", mode: .dictation, text: "另一个会话")
    while notifications.runNext() {}
    verify(received.isEmpty, "Cancelled or unrelated segments cannot commit")
    client.attachIntentSession(sessionId: "current")
    bus.publishSegment(sessionId: "current", mode: .dictation, text: "本次提交")
    while notifications.runNext() {}
    client.drainSegments()
    verify(received == ["本次提交"], "Exactly one matching voice commit")
    verify(bus.drainSegments(afterSeq: 0, matchingSessionId: "current").segments.isEmpty && bus.drainSegments(afterSeq: 0, matchingSessionId: "cancelled").segments.isEmpty, "Consumed and cancelled segments removed")
    client.cancelActiveSession()
    print("PASS: partial refresh, deferred learning, editor routing, stale completion, context, voice cancellation")
}
