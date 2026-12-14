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

private func waitForReadback() {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.85))
}

private func verifyWindowRefillAndRefusal() {
    let h = OrderingHarness(mode: .fourteenXiaohe)
    let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    for length in 47...50 {
        for prefix in [String(repeating: "x", count: length), String(alphabet.prefix(length))] {
            for stepped in [false, true] {
                h.editor.before = prefix
                h.editor.after = "f"
                h.editor.withholdReadback = true
                h.coordinator.start(editor: h.editor)
                let session = h.coordinator.state.sessionId
                h.input("nihc")
                h.coordinator.accept(.mixed("A"))
                h.coordinator.accept(.backspace)
                h.input("h")
                h.pump()
                if stepped {
                    h.editor.before = prefix + "你好A"
                    h.coordinator.textDidChangeExternally()
                    verify(h.coordinator.state.composition.preedit == "h", "Insertion acknowledgement")
                }
                h.editor.before = prefix + "你好"
                h.coordinator.textDidChangeExternally()
                h.coordinator.textDidChangeExternally()
                verify(h.coordinator.state.sessionId == session && h.coordinator.state.composition.preedit == "h",
                       "Exact left-edge refill preserves h")
                h.input("c")
                h.pump()
                verify(h.coordinator.state.composition.preedit == "hc", "Continue after acknowledged delete")
                print("  REFILL length=\(length) first=\(prefix.first!) stepped=\(stepped) h -> hc PASS")
            }
        }
    }
    for mutation in ["left", "suffix", "selection"] {
        h.editor.before = alphabet
        h.editor.after = "f"
        h.coordinator.start(editor: h.editor)
        let session = h.coordinator.state.sessionId
        h.input("nihc")
        h.coordinator.accept(.mixed("A"))
        h.coordinator.accept(.backspace)
        h.input("h")
        h.pump()
        h.editor.before = alphabet + "你好"
        if mutation == "left" { h.editor.before = "!" + h.editor.before.suffix(47) }
        if mutation == "suffix" { h.editor.after = "z" }
        if mutation == "selection" { h.editor.selection = "changed" }
        h.coordinator.textDidChangeExternally()
        verify(h.coordinator.state.sessionId != session && !h.coordinator.state.composition.active,
               "External change must retire an old gesture")
        print("  EXTERNAL \(mutation) PASS")
    }
    let cases = ["reject", "late", "newer", "switch", "selection"]
    let trials = cases.map { _ in OrderingHarness(mode: .fourteenXiaohe) }
    let replacement = VerifyMockEditor()
    for (kind, trial) in zip(cases, trials) {
        trial.editor.acceptedCharacters = 0
        trial.input("nihc")
        trial.coordinator.accept(.mixed("A"))
        trial.pump()
        trial.editor.acceptedCharacters = nil
        trial.coordinator.accept(.text("，"))
        trial.pump()
        verify(trial.editor.before == "已有，" && trial.coordinator.state.notice.isEmpty, "Follow-up alone accepted")
        if kind == "late" {
            trial.editor.before = "已有你好A，"
            trial.coordinator.textDidChangeExternally()
        } else if kind == "newer" {
            trial.input("n")
            trial.coordinator.accept(.mixed("A"))
            trial.pump()
        } else if kind == "switch" {
            trial.coordinator.start(editor: replacement)
        } else if kind == "selection" {
            trial.editor.selection = "外部改选"
            trial.coordinator.textDidChangeExternally()
        }
    }
    waitForReadback()
    for (kind, trial) in zip(cases, trials) {
        let message = kind == "reject" ? "未确认输入，请检查原文" : kind == "newer" ? "A 未输入，补全后重选" : ""
        verify(trial.coordinator.state.notice == message, "Selective refusal respects newer notices and editor changes")
        verify(trial.editor.inserted == ["你好A", "，"], "Each write dispatched once")
        verify(MigalaCoreBridge.backupUserDict(path: trial.dictionaryPath)?.contains("你好") != true, "No learning for refusal")
        print("  SELECTIVE \(kind) notice=\(message) PASS")
    }
}

private func verifyInterleavedAcknowledgements() {
    verifyWindowRefillAndRefusal()
    let edits: [(KeyboardAction, String)] = [(.text("，"), "，"), (.enter, "\n"), (.text(" "), " "),
                                           (.text("b"), "b"), (.backspace, "")]
    for (edit, value) in edits {
        for merged in [false, true] {
            let h = OrderingHarness(mode: .fourteenXiaohe)
            h.editor.withholdReadback = true
            h.input("nihc")
            h.coordinator.accept(.mixed("A"))
            h.coordinator.accept(edit)
            h.input("h")
            h.pump()
            let expected = value.isEmpty ? "已有你好" : "已有你好A" + value
            verify(h.editor.inserted == (value.isEmpty ? ["你好A"] : ["你好A", value]), "Each insert dispatched once")
            verify(h.editor.deletionCount == (value.isEmpty ? 1 : 0), "Only backspace deletes")
            verify(h.coordinator.state.notice.isEmpty, "No immediate refusal for delayed writes")
            for context in merged ? [expected] : ["已有你好A", expected] {
                h.editor.before = context
                for _ in 0..<2 {
                    h.coordinator.textDidChangeExternally()
                    h.pump()
                    verify(h.coordinator.state.composition.preedit == "h", "Interleaved acknowledgement preserves h")
                }
            }
            h.input("c")
            h.pump()
            verify(h.coordinator.state.composition.preedit == "hc", "Continue typing after intermediate confirmation")
            verify(h.coordinator.state.notice.isEmpty, "No false feedback on success")
            print("  INTERLEAVED edit=\(edit) merged=\(merged) h -> hc PASS")
        }
    }
    let cases = ["single", "step", "merged", "readbackOnly", "replacement", "external", "refused"]
    let trials = cases.map { _ in OrderingHarness(mode: .fourteenXiaohe) }
    let replacement = VerifyMockEditor()
    for (key, h) in zip(cases, trials) {
        h.editor.withholdReadback = true
        h.input("nihc")
        h.coordinator.accept(.mixed("A"))
        if key == "merged" || key == "step" { h.coordinator.accept(.mixed("1")) }
        h.input("h")
        h.pump()
        verify(h.coordinator.state.notice.isEmpty, "Wait before reporting refusal")
        if key == "replacement" { h.coordinator.start(editor: replacement) }
        if key == "external" {
            h.editor.selection = "有"
            h.coordinator.textDidChangeExternally()
            verify(!h.coordinator.state.composition.active, "External selection retires old preedit")
        }
        // Measure early feedback per editor. Preparing the other six cases on a slow
        // runner can otherwise exhaust the first editor’s 700 ms refusal deadline.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.39))
        verify(h.coordinator.state.notice.isEmpty, "Slow mixed success has no transient warning")
        if ["single", "step", "merged", "readbackOnly"].contains(key) {
            if key == "step" {
                h.editor.before += "你好A"
                h.coordinator.textDidChangeExternally()
                h.editor.before += "1"
            } else {
                h.editor.before += h.editor.inserted.joined()
            }
            if key != "readbackOnly" { h.coordinator.textDidChangeExternally() }
        }
    }
    waitForReadback()
    for (key, h) in zip(cases, trials) {
        h.pump()
        let rejected = key == "refused"
        verify(h.coordinator.state.notice.isEmpty != rejected, "Only unchanged writes report refusal")
        verify(h.editor.inserted.count == (["merged", "step"].contains(key) ? 2 : 1), "No duplicate writes")
        verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("你好") != true, "Delayed readback cannot learn")
        if key == "refused" {
            h.editor.before += "你好A"
            h.coordinator.textDidChangeExternally()
            verify(h.coordinator.state.notice.isEmpty, "Late matching confirmation retracts the warning")
        }
        print("  RECHECK \(key) PASS")
    }
}

private func verifyInsertionAcknowledgements() {
    verifyInterleavedAcknowledgements()
    for kind in ["sync", "step", "merged", "manual", "segment", "unreadable"] {
        let h = OrderingHarness(mode: .fourteenXiaohe)
        h.editor.withholdReadback = kind != "sync" && kind != "unreadable"
        h.editor.unreadable = kind == "unreadable"
        if kind == "sync" { h.editor.onInsert = { [weak h] in h?.coordinator.textDidChangeExternally() } }
        h.coordinator.start(editor: h.editor)
        h.input("nihc")
        h.pump()
        let session = h.coordinator.state.sessionId
        let segment = kind == "segment"
        let manual = kind == "manual" || segment
        if manual {
            let word = segment ? "你" : "你好"
            verify(h.choose(word) == word, "Manual candidate exists")
        } else {
            h.coordinator.accept(.mixed("A"))
            h.coordinator.accept(.mixed("1"))
        }
        h.pump()
        if !segment { h.input("h") }
        h.pump()
        let code = segment ? "hc" : "h"
        let dispatched = manual ? [segment ? "你" : "你好"] : ["你好A", "1"]
        verify(h.editor.inserted == dispatched && h.coordinator.state.composition.preedit == code, "Pre-ack state")
        let changes = kind == "merged" ? [dispatched.joined()] : dispatched
        for change in changes {
            if h.editor.withholdReadback { h.editor.before += change }
            for _ in 0..<2 {
                h.coordinator.textDidChangeExternally()
                h.pump()
                verify(h.coordinator.state.sessionId == session && h.coordinator.state.composition.preedit == code,
                       "Own callback preserves remaining code")
            }
        }
        if kind != "sync" {
            verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("你好") != true, "No deferred learning")
        }
        if !h.editor.unreadable {
            h.editor.adjustTextPosition(byCharacterOffset: -1)
            h.coordinator.textDidChangeExternally()
            h.pump()
            verify(!h.coordinator.state.composition.active, "Moving back to an acknowledged position is external")
        }
        print("  ACK \(kind) preserved=\(code) calls=\(dispatched)")
    }
    let split = OrderingHarness(mode: .fourteenXiaohe)
    split.editor.withholdReadback = true
    split.input("nihc")
    split.pump()
    _ = split.choose("你")
    split.coordinator.accept(.mixed("A"))
    split.coordinator.accept(.mixed("1"))
    split.input("h")
    split.pump()
    verify(split.editor.inserted == ["你", "好A", "1"], "Segment followed by two mixed writes")
    for text in ["你", "好A1"] {
        split.editor.before += text
        verify(split.coordinator.validatePosition(), "Acknowledge by controller before notification")
        split.coordinator.textDidChangeExternally()
        split.pump()
        verify(split.coordinator.state.composition.preedit == "h", "Partial, then combined acknowledgement")
    }
    verify(MigalaCoreBridge.backupUserDict(path: split.dictionaryPath)?.contains("你好") != true, "No late learning after segment")
    print("  ACK split + mixed partial/merged preserved=h")
    for direct in [false, true] {
        for missingSuffix in [false, true] {
            for allowLearning in [false, true] {
                for rejected in [false, true] {
                    let h = OrderingHarness(mode: .fourteenXiaohe, allowLearning: allowLearning)
                    h.editor.missingSuffix = missingSuffix
                    h.coordinator.start(editor: h.editor)
                    if rejected { h.editor.acceptedCharacters = 0 }
                    if !direct { h.input("nihc") }
                    h.coordinator.accept(.mixed("A"))
                    h.pump()
                    verify(h.editor.inserted == [direct ? "A" : "你好A"], "One dispatch per release")
                    if rejected { waitForReadback() }
                    verify(h.coordinator.state.notice.isEmpty != rejected, "Readable prefix controls refusal feedback")
                    let learned = MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("你好") == true
                    verify(learned == (!direct && !missingSuffix && allowLearning && !rejected), "Exact confirmation gate")
                }
            }
        }
    }
    print("  FEEDBACK direct/combined, nil suffix, no learning, accept/refuse PASS")
}

private func verifyMixedDelivery() {
    for count in 0...3 {
        let h = OrderingHarness(mode: .fourteenXiaohe)
        h.editor.acceptedCharacters = count
        h.input("nihc")
        h.coordinator.accept(.mixed("A"))
        h.pump()
        let learned = MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("你好") == true
        verify(h.editor.inserted == ["你好A"], "Single mixed dispatch")
        verify(h.editor.before == "已有" + String("你好A".prefix(count)), "Filtered text")
        verify(learned == (count == 3), "Learn only after exact readback")
        if count == 0 { waitForReadback() }
        verify(h.coordinator.state.notice.isEmpty == (count == 3), "Rejected or truncated feedback")
        print("  HOST accepted=\(count) learned=\(learned) dispatches=\(h.editor.inserted.count)")
    }
    for delayed in [false, true] {
        let h = OrderingHarness(mode: .fourteenXiaohe)
        h.editor.withholdReadback = delayed
        if !delayed { h.editor.readWindow = 3 }
        h.input("nihc")
        h.coordinator.accept(.mixed("A"))
        h.pump()
        if delayed {
            h.input("h")
            h.editor.before += "你好A"
        }
        h.coordinator.textDidChangeExternally()
        h.pump()
        if delayed { verify(h.coordinator.state.composition.preedit == "h", "Own async acknowledgement preserves new code") }
        verify(h.editor.inserted == ["你好A"], "Never retry uncertain writes")
        verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("你好") != true, "Skip uncertain learning")
    }
    for range in [false, true] {
        for notify in [false, true] {
            let h = OrderingHarness(mode: .fourteenXiaohe)
            h.input("ni")
            h.pump()
            h.coordinator.accept(.mixed("A"))
            h.worker.sync {}
            h.editor.adjustTextPosition(byCharacterOffset: -1)
            if range { h.editor.selection = "有" }
            if notify { h.coordinator.textDidChangeExternally() }
            h.pump()
            verify(h.editor.inserted.isEmpty, "Moved caret invalidates pending delivery")
        }
    }
    let own = OrderingHarness(mode: .fourteenXiaohe)
    own.coordinator.accept(.mixed("A"))
    own.input("ni")
    own.coordinator.textDidChangeExternally()
    own.coordinator.accept(.mixed("1"))
    own.pump()
    verify(own.editor.before == "已有A你1", "Own selection callback keeps the next mutation")
    print("  HOST delayed, sliding, external caret, selected range and own callbacks PASS")
}

private func verifyCandidateVersions() {
    let stale = OrderingHarness(mode: .fourteenQuanpin)
    stale.input("n")
    stale.pump()
    stale.hold(true) {
        stale.input("ibv")
        _ = stale.choose("你")
    }
    verify(stale.editor.inserted.isEmpty && stale.coordinator.state.composition.preedit == "nibv", "Reject obsolete selection")
    verify(stale.coordinator.state.notice.contains("重新选词"), "Stale selection feedback")
    for (index, remaining) in [(215, "ibv"), (2, "bv")] {
        let h = OrderingHarness(mode: .fourteenQuanpin, allowLearning: false)
        h.input("nibv")
        h.pump()
        let list = h.coordinator.state.composition.candidates
        let ranked = NeuralRerankerSession.applyScores(candidates: list, slots: [0, index], neuralScores: [-100, 100])
        h.coordinator.accept(.select(index: 0, candidate: ranked[0]))
        h.pump()
        verify(h.editor.inserted == ["你"] && h.coordinator.state.composition.preedit == remaining, "Exact consumption after ranking")
        print("  SPAN native=\(index) remaining=\(remaining)")
    }
}

private func verifyDelayedSelectionReversal() {
    let h = OrderingHarness(mode: .fourteenXiaohe)
    let editor = h.editor
    let session = h.coordinator
    for selected in ["中", "中👩🏾‍💻文", "", String(repeating: "中a", count: 36)] {
        for side in [-1, 1] {
            for split in [false, true] {
                editor.before = "ax"
                editor.after = "yz"
                editor.selection = selected.isEmpty ? nil : selected
                editor.deferMove = true
                session.start(editor: editor)
                let drag = session.beginCursorDrag()!
                verify(drag(side), "Deferred collapse")
                let reverse = split ? session.beginCursorDrag()! : drag
                verify(reverse(-side), "Reverse before readback")
                h.input("n")
                h.pump()
                editor.deferMove = false
                editor.adjustTextPosition(byCharacterOffset: side)
                if split {
                    session.textDidChangeExternally()
                    verify(session.state.composition.preedit == "n", "Intermediate collapse preserves n")
                }
                editor.adjustTextPosition(byCharacterOffset: -side)
                session.textDidChangeExternally()
                h.pump()
                let expected = selected.isEmpty ? "ax" : "ax" + (side < 0 ? selected.prefix(1) : selected.dropLast())
                verify(editor.before == expected && editor.selection == nil, "Reverse from correct edge")
                verify(session.state.composition.preedit == "n", "Own delayed reversal preserves n")
                editor.selection = "外"
                session.textDidChangeExternally()
                verify(!session.state.composition.active, "External selection still retires n")
            }
        }
    }
    print("  DRAG selection collapse, reverse, re-grab, split/merged callbacks and external selection PASS")
}

private func verifyCursorDrag() {
    verifyDelayedSelectionReversal()
    for (window, afterWindow) in [(16,16), (47,47), (48,48), (49,49), (48,32), (32,48)] {
        let host = OrderingHarness(mode: .fourteenXiaohe)
        let client = host.editor
        let session = host.coordinator
        let text = String(repeating: "a", count: 60)
        client.readWindow = window
        client.afterWindow = afterWindow
        client.before = text
        client.after = text
        session.start(editor: client)
        verify(session.beginCursorDrag()?(-1) == true && session.beginCursorDrag()?(1) == true,
               "Repeated truncated readback permits a second gesture")
        host.input("nihc")
        session.accept(.mixed("A"))
        host.pump()
        verify(client.before == text + "你好A", "Full mixed commit on sliding host")
        verify(MigalaCoreBridge.backupUserDict(path: host.dictionaryPath)?.contains("你好") == true,
               "Sliding host retains verified learning")
        client.before = text
        session.start(editor: client)
        verify(session.beginCursorDrag()?(-1) == true, "Move before external selection")
        host.input("n")
        host.pump()
        client.selection = "x"
        session.textDidChangeExternally()
        host.pump()
        verify(!session.state.composition.active, "External selection retires pending code")
    }
    let delayed = OrderingHarness(mode: .fourteenXiaohe)
    delayed.editor.before = "aaaa"
    delayed.editor.after = "aaaa"
    delayed.editor.deferMove = true
    delayed.coordinator.start(editor: delayed.editor)
    verify(delayed.coordinator.beginCursorDrag()?(-1) == true, "Ambiguous deferred move")
    delayed.input("n")
    delayed.editor.deferMove = false
    delayed.editor.adjustTextPosition(byCharacterOffset: -1)
    delayed.coordinator.textDidChangeExternally()
    delayed.pump()
    verify(delayed.coordinator.state.composition.preedit == "n", "Repeated text delayed callback keeps n")
    for missingSuffix in [true, false] {
        delayed.editor.before = "中文a👩🏾‍💻🇨🇳"
        delayed.editor.after = "xy"
        delayed.editor.missingSuffix = missingSuffix
        delayed.editor.deferMove = true
        delayed.coordinator.start(editor: delayed.editor)
        let gesture = delayed.coordinator.beginCursorDrag()!
        verify(gesture(-1) && gesture(-1), "Send consecutive moves")
        verify(delayed.coordinator.beginCursorDrag()?(-1) == true, "Re-drag before acknowledgement")
        delayed.input("n")
        delayed.editor.deferMove = false
        delayed.editor.adjustTextPosition(byCharacterOffset: -3)
        delayed.coordinator.textDidChangeExternally()
        delayed.pump()
        verify(delayed.coordinator.state.composition.preedit == "n", "Coalesced notification keeps first key")
    }
    delayed.editor.before = String(repeating: "ab中", count: 40)
    delayed.editor.after = "xyz"
    delayed.editor.missingSuffix = false
    delayed.editor.deferMove = true
    delayed.coordinator.start(editor: delayed.editor)
    let merged = delayed.coordinator.beginCursorDrag()!
    for _ in 0..<40 { verify(merged(-1), "Long unacknowledged gesture") }
    delayed.input("n")
    delayed.editor.deferMove = false
    delayed.editor.adjustTextPosition(byCharacterOffset: -40)
    delayed.coordinator.textDidChangeExternally()
    delayed.pump()
    verify(delayed.coordinator.state.composition.preedit == "n", "Bounded history retains cumulative offset")
    print("  DRAG fixed windows, verified learning, external selection, merged and delayed echo PASS")
    let h = OrderingHarness(mode: .fourteenXiaohe)
    let c = h.coordinator
    let e = h.editor
    for length in [47, 48, 49, 60] {
        for step in [-1, 1] {
            e.before = String(repeating: "a", count: length)
            e.after = e.before
            c.start(editor: e)
            let drag = c.beginCursorDrag()!
            let count = min(length, 55)
            for _ in 0..<count { verify(drag(step), "Repeated window step") }
            verify(e.before.count == length + step * count && e.after.count == length - step * count,
                   "Repeated window caret")
            verify(c.beginCursorDrag() != nil, "Next gesture after identical readback")
        }
    }
    let long = String(repeating: "中a", count: 2500)
    e.before = long + "👩🏾‍💻🇨🇳e\u{301}"
    e.after = "完"
    c.start(editor: e)
    e.onMove = { [weak c] in c?.textDidChangeExternally() }
    let drag = c.beginCursorDrag()!
    verify(drag(-3) && e.before == long, "Emoji clusters")
    verify(drag(4) && e.after == "" && drag(1), "Reverse and clamp")
    c.textDidChangeExternally()
    h.input("n")
    c.textDidChangeExternally()
    h.pump()
    verify(c.state.composition.preedit == "n" && c.beginCursorDrag() == nil, "Self callback preserves first key")
    e.before = "ax"
    e.after = "yz"
    e.selection = "中"
    c.start(editor: e)
    verify(!drag(1), "Expired gesture")
    let collapse = c.beginCursorDrag()!
    verify(collapse(-1) && e.after == "中yz", "Existing selection")
    e.before = "outside"
    verify(!collapse(1) && e.before == "outside", "External selection")
    e.before = "ab"
    e.after = "cd"
    c.start(editor: e)
    e.deferMove = true
    verify(c.beginCursorDrag()!(-1), "Delayed adjustment")
    h.input("n")
    e.deferMove = false
    e.adjustTextPosition(byCharacterOffset: -1)
    h.pump()
    verify(c.state.composition.preedit == "n", "Delayed movement preserves first key")
    let privateEditor = VerifyMockEditor(route: EditorRoute(panel: MigalaPanels.english, allowChinese: false,
                                                            allowLearning: false, privateInput: true))
    c.start(editor: privateEditor)
    verify(c.beginCursorDrag() == nil && privateEditor.reads == 0, "Private document")
    c.warmEngine()
    c.start(editor: e, settings: KeyboardSettings(chineseMode: .fourteenXiaohe))
    h.input("nihc")
    h.pump()
    verify(h.choose("你好") == "你好", "Immediate burst after switching fields")
    print("  DRAG graphemes, reverse, boundary, selection, synchronous/delayed callbacks, privacy, burst PASS")
}

private func verifyComposedPeriod() {
    for digit in ["3", "３"] {
        for delayed in [false, true] {
            let h = OrderingHarness(mode: .fourteenXiaohe)
            let editor = h.editor
            editor.before = digit
            editor.withholdReadback = delayed
            h.coordinator.start(editor: editor)
            h.input("ni")
            h.pump()
            h.coordinator.accept(.text("。"))
            h.pump()
            verify(editor.inserted == ["你", "。"], "Period after candidate with delayed readback")
            if delayed {
                editor.withholdReadback = false
                editor.before += editor.inserted.joined()
                h.coordinator.textDidChangeExternally()
            }
            verify(editor.before == digit + "你。", "Composed sentence after digit")
            editor.before = digit
            editor.after = "你。"
            h.coordinator.textDidChangeExternally()
            h.coordinator.accept(.text("。"))
            verify(editor.before == digit + ".", "External caret uses current digit")
        }
        let h = OrderingHarness(mode: .fourteenXiaohe)
        h.editor.before = ""
        h.editor.withholdReadback = true
        h.coordinator.start(editor: h.editor)
        h.coordinator.accept(.text(digit))
        h.coordinator.accept(.text("。"))
        h.pump()
        verify(h.editor.inserted == [digit, "。"], "Unconfirmed digit cannot authorize decimal conversion")
        h.editor.withholdReadback = false
        h.editor.acceptedCharacters = 0
        h.editor.before = digit
        h.editor.inserted.removeAll()
        h.coordinator.start(editor: h.editor)
        h.input("ni")
        h.pump()
        h.coordinator.accept(.text("。"))
        h.pump()
        verify(h.editor.before == digit && h.editor.inserted == ["你", "。"], "Rejected candidate and period are sent once")
    }
    print("  PASS composed period with delayed, synchronous, rejected and external caret edits")
}

private func verifySymbolInput() {
    let h = OrderingHarness(mode: .fourteenXiaohe)
    let session = h.coordinator
    let editor = h.editor
    for source in [MigalaPanels.english, MigalaPanels.chinese] {
        session.accept(.switchPanel(source))
        session.accept(.switchPanel(MigalaPanels.number))
        session.accept(.switchPanel(MigalaPanels.symbols))
        h.pump()
        verify(session.state.englishSymbols == (source == MigalaPanels.english), "Symbols through number pad")
    }
    editor.before = ""
    for value in ["3", "。", "1", "4"] { session.accept(.text(value)) }
    h.pump()
    verify(editor.before == "3.14", "Digital prefix at delivery")
    session.accept(.cursor(-3))
    session.accept(.text("。"))
    h.pump()
    verify(editor.before == "3." && editor.after == ".14", "Decimal after caret move")
    for digit in ["３", "١", "४", "𝟛"] {
        editor.before = digit
        session.accept(.text("。"))
        verify(editor.before == digit + ".", "Unicode decimal digit before caret")
    }
    for other in ["①", "Ⅲ", "²", "½", "三", "3️⃣", "３ "] {
        editor.before = other
        session.accept(.text("。"))
        verify(editor.before == other + "。", "Ordinary punctuation after non-decimal scalar")
    }
    editor.before = "3"
    editor.after = ""
    editor.unreadable = true
    session.accept(.text("。"))
    verify(editor.before == "3。", "No inference without live context")
    editor.unreadable = false
    editor.before = "3"
    session.start(editor: editor, clipboardSnippet: "。")
    session.accept(.pasteClipboard)
    session.accept(.text("3"))
    session.commitDictation("。中")
    h.pump()
    verify(editor.before == "3。3。中", "Clipboard and dictation are verbatim")
    editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    editor.before = "3"
    editor.reads = 0
    session.start(editor: editor)
    session.accept(.text("。"))
    h.pump()
    verify(editor.reads == 0 && editor.before == "3。", "Private editor must not be queried")
}

func verifyCoordinatorOrdering() {
    verifyComposedPeriod()
    verifySymbolInput()
    verifyCursorDrag()
    verifyInsertionAcknowledgements()
    verifyMixedDelivery()
    verifyCandidateVersions()
    verifySessionBoundaries()
    for held in [true, false] {
        let h = OrderingHarness(mode: .fourteenXiaohe, allowLearning: false)
        h.hold(held) {
            h.input("B")
            h.coordinator.accept(.mixed("X"))
        }
        verify(h.coordinator.state.composition.preedit == "B" && h.editor.before == "已有", "Preserve partial initial")
        h.coordinator.accept(.backspace)
        h.hold(held) {
            h.input("nihc")
            h.coordinator.accept(.mixed("A"))
            h.coordinator.accept(.mixed("1"))
            h.input("uijp")
        }
        verify(h.editor.before == "已有你好A1", "Ordered mixed insertion")
        verify(h.choose("世界") == "世界", "Exact second phrase")
        h.pump()
        verify(h.editor.before == "已有你好A1世界", "Mixed sequence with no duplicate")
        h.input("BUGC")
        h.pump()
        let top = h.coordinator.state.composition.candidates.first!.text
        h.coordinator.accept(.mixed("Q"))
        h.pump()
        verify(h.editor.before.hasSuffix(top + "Q"), "Grouped unselected composition follows visible top")
    }
    print("  MIXED 你好A1世界 / grouped / incomplete / held worker and held main PASS")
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
                    case 3: harness.coordinator.accept(.setMode(.fourteenMicrosoft))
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
                for target in [MigalaInputMode.fourteenMicrosoft, .t9Quanpin, .xiaohe, .fourteenQuanpin, .qwertyQuanpin, mode] {
                    preferences.setChineseMode(target)
                    cycle.coordinator.applySettings(preferences.settings())
                }
            }
            verify(cycle.coordinator.state.settings.chineseMode == mode && cycle.editor.before == "已有明天"
                   && !cycle.coordinator.state.composition.active, "Direct mode selection preserves accepted commit")
            defaults.removePersistentDomain(forName: suite)
            cases += 1
        }
        print("  ORDERING \(mode): first-key panel/delete/space/Enter, burst, accepted/partial commit, mode/menu, no-learning PASS")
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
