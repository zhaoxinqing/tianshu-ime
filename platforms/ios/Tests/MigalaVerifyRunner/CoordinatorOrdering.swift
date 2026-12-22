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

    init(mode: MigalaInputMode, allowLearning: Bool = true, reranker: NeuralRerankerSession? = nil) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dictionaryPath = directory.appendingPathComponent("user.tsv").path
        editor = VerifyMockEditor(route: EditorRoute(allowLearning: allowLearning))
        editor.before = reranker == nil ? "已有" : "咱们今天下午和同事一起去"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dictionary = root.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
        let path = dictionaryPath
        let mainQueue = main
        coordinator = InputSessionCoordinator(
            engineFactory: { MigalaCoreBridge(dictPath: dictionary, userDictPath: path) },
            reranker: reranker, worker: worker, postToMain: { mainQueue.append($0) }, onRender: { _, _ in })
        coordinator.applySettings(KeyboardSettings(chineseMode: mode, neuralRerankEnabled: reranker != nil,
                                                   nextWordPredictionEnabled: reranker != nil))
        coordinator.start(editor: editor)
        pump()
    }

    deinit {
        coordinator.finish()
        worker.sync {}
        while main.runNext() {}
        try? FileManager.default.removeItem(at: directory)
    }

    func pump(limit: Int = 200) {
        for _ in 0..<limit {
            worker.sync {}
            if !main.runNext() { return }
        }
        verify(false, "Coordinator action queue did not settle")
    }

    func input(_ code: String) {
        for key in code {
            if coordinator.state.settings.chineseMode.panelId == MigalaPanels.chinese {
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
            verify(h.coordinator.state.sessionId != session, "Moving back to an acknowledged position is external")
            if segment {
                verify(!h.coordinator.state.composition.active, "Retire split phrase across positions")
            } else {
                verify(h.coordinator.state.composition.preedit == code && !h.coordinator.state.notice.isEmpty,
                       "Keep the fresh preedit for explicit reselection at the changed position")
            }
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
                    verify(learned == (!direct && allowLearning && !rejected), "Exact confirmation gate")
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
    for (units, remaining) in [(1, "ibv"), (2, "bv")] {
        let h = OrderingHarness(mode: .fourteenQuanpin, allowLearning: false)
        h.input("nibv")
        h.pump()
        let list = h.coordinator.state.composition.candidates
        guard let index = list.firstIndex(where: { $0.text == "你" && $0.consumedUnits == units }), index > 0 else {
            verify(false, "Missing alternative consumption span for 你")
            return
        }
        let ranked = NeuralRerankerSession.applyScores(candidates: list, slots: [0, index], neuralScores: [-100, 100])
        verify(ranked[0].text == "你" && ranked[0].consumedUnits == units, "Promoted exact consumption span")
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

private func frequency(_ h: OrderingHarness, _ word: String) -> Int {
    guard let rows = MigalaCoreBridge.backupUserDict(path: h.dictionaryPath) else {
        verify(false, "Expected readable test dictionary")
        return -1
    }
    for row in rows.split(separator: "\n") {
        let fields = row.split(separator: "\t")
        if fields.count >= 3 && fields[0] == word { return Int(fields[2]) ?? -1 }
    }
    return 0
}

// Run with a local Q4 fixture. Hold both publications until we can prove that
// the prediction missed the synchronous window and follows the editor write.
private func verifyLatePredictionAfterWrite() {
    guard let path = ProcessInfo.processInfo.environment["MIGALA_RERANKER_DIR"] else { return }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = TextRerankerModelStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID().uuidString
    try! FileManager.default.copyItem(at: URL(fileURLWithPath: path).resolvingSymlinksInPath(),
                                      to: root.appendingPathComponent(id))
    try! id.write(to: root.appendingPathComponent("active"), atomically: true, encoding: .utf8)
    let model = store.active()
    verify(model != nil, "Expected local Q4 model")
    for reject in [true, false] {
        let session = NeuralRerankerSession(activeModelProvider: { model })
        defer { session.close() }
        let h = OrderingHarness(mode: .xiaohe, reranker: session)
        if reject { h.editor.acceptedCharacters = 0 }
        h.input("gs")
        h.pump()
        Thread.sleep(forTimeInterval: 0.2)
        h.pump()
        session.trimMemory()
        verify(h.choose("公") == "公", "Expected 公")
        h.worker.sync {}
        let deadline = Date().addingTimeInterval(3)
        while h.main.count < 2 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        verify(h.main.count == 2, "Expected separate write and delayed Q4 prediction callbacks")
        verify(h.main.runNext(), "Expected editor write callback")
        let initial = h.coordinator.state.predictions
        h.pump()
        let final = h.coordinator.state.predictions
        verify(reject ? initial.isEmpty && final.isEmpty : !initial.isEmpty && final != initial,
               "Only confirmed writes accept a late prediction")
        verify(frequency(h, "公") == (reject ? 0 : 1), "Prediction must follow editor confirmation")
    }
}

private func verifyPreciseDoubleReadings() {
    for (code, text, count) in [("h", "哼", 0), ("lgh", "冷哼", 1)] {
        let h = OrderingHarness(mode: .xiaohe)
        h.input(code)
        h.pump()
        verify(h.choose(text) == text, "Expected short code candidate")
        h.pump()
        verify(h.editor.before.hasSuffix(text) && frequency(h, text) == count, "Learn only unique short codes")
    }
    for scenario in ["confirm", "disabled", "reject", "cancel"] {
        let h = OrderingHarness(mode: .xiaohe, allowLearning: scenario != "disabled")
        if scenario == "reject" { h.editor.acceptedCharacters = 0 }
        h.input("lghg")
        h.pump()
        verify(h.choose("冷哼") == "冷哼", "Select lexical word with ambiguous final")
        h.worker.sync {}
        if scenario == "cancel" { h.coordinator.finish() }
        h.pump()
        verify(frequency(h, "冷哼") == (scenario == "confirm" ? 1 : 0), "Word learning gate \(scenario)")
        if scenario == "confirm" {
            verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("冷哼\tleng heng\t1") == true, "Learn lexical reading")
        }
    }
    for code in ["eg", "oc"] {
        let h = OrderingHarness(mode: .xiaohe)
        h.input(code)
        h.pump()
        _ = h.choose("嗯")
        h.pump()
        verify(h.editor.inserted == ["嗯"], "Shared and exact codes both commit")
        verify(frequency(h, "嗯") == (code == "eg" ? 0 : 1), "Only learn resolved readings")
        if code == "oc" {
            verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("嗯\tng\t1") == true, "Learn exact ng")
        }
    }
    let h = OrderingHarness(mode: .xiaohe)
    h.input("blmm")
    h.pump()
    _ = h.choose("𰻝")
    h.pump()
    verify(h.coordinator.state.composition.preedit == "mm", "Keep unconsumed keys")
    _ = h.choose("面")
    h.pump()
    verify(h.editor.inserted == ["𰻝", "面"], "Commit each segment once")
    verify(MigalaCoreBridge.backupUserDict(path: h.dictionaryPath)?.contains("𰻝面\tbiang mian\t1") == true, "Learn confirmed segments")
}

private func verifyCommitRecovery() {
    for timing in ["before", "worker", "notification", "mixed", "unreadable"] {
        let h = OrderingHarness(mode: .xiaohe)
        let session = h.coordinator
        h.input("vsgo")
        h.pump()
        if timing == "before" { h.editor.before = "新位置" }
        if timing == "mixed" { session.accept(.mixed("A")) } else { _ = h.choose("中国") }
        h.worker.sync {}
        if timing == "unreadable" { h.editor.unreadable = true } else { h.editor.before = "新位置" }
        if timing == "notification" { session.textDidChangeExternally() }
        h.pump()
        verify(h.editor.inserted.isEmpty && frequency(h, "中国") == 0, "stale write \(timing)")
        verify(session.state.composition.preedit == "vsgo" && !session.state.notice.isEmpty, "recover \(timing)")
        if timing == "unreadable" {
            h.editor.unreadable = false
            session.textDidChangeExternally()
        }
        _ = h.choose("中国")
        h.pump()
        verify(h.editor.inserted == ["中国"] && frequency(h, "中国") == 1, "reselect \(timing)")
    }

    let movedSegment = OrderingHarness(mode: .xiaohe)
    movedSegment.input("vsgo")
    movedSegment.pump()
    _ = movedSegment.choose("中")
    movedSegment.pump()
    movedSegment.editor.adjustTextPosition(byCharacterOffset: -1)
    movedSegment.coordinator.textDidChangeExternally()
    verify(!movedSegment.coordinator.state.composition.active, "retire already split phrase on external move")

    let zero = OrderingHarness(mode: .t9Shuangpin)
    zero.input("8146")
    zero.pump()
    zero.input("0")
    zero.worker.sync {}
    zero.editor.before = "光标"
    zero.pump()
    verify(zero.coordinator.state.composition.preedit == "8146" && zero.editor.inserted.isEmpty, "T9 zero retains input")
    if zero.coordinator.state.composition.active {
        _ = zero.choose()
        zero.pump()
        verify(zero.editor.before == "光标中国", "T9 zero can reselect")
    }

    let moved = OrderingHarness(mode: .xiaohe)
    moved.input("vsgo")
    moved.pump()
    moved.editor.before = "新"
    moved.coordinator.textDidChangeExternally()
    verify(moved.coordinator.state.composition.preedit == "vsgo", "notified caret between keys")
    let queued = OrderingHarness(mode: .xiaohe)
    queued.input("vsgo")
    queued.pump()
    _ = queued.choose()
    queued.coordinator.accept(.switchPanel(MigalaPanels.english))
    queued.editor.before = "变动"
    queued.pump()
    verify(queued.coordinator.panel == MigalaPanels.english && queued.editor.inserted.isEmpty, "panel after stale commit")

    let queuedSlip = OrderingHarness(mode: .xiaohe)
    queuedSlip.input("vsgo")
    queuedSlip.pump()
    _ = queuedSlip.choose()
    queuedSlip.coordinator.accept(.text("。"))
    queuedSlip.editor.before = "移动"
    queuedSlip.pump()
    verify(queuedSlip.editor.before == "移动" && queuedSlip.coordinator.state.composition.preedit == "vsgo",
           "queued punctuation cannot trigger a blind retry")
    let blocked = OrderingHarness(mode: .xiaohe)
    blocked.input("vsgo")
    blocked.pump()
    blocked.editor.unreadable = true
    _ = blocked.choose()
    blocked.pump()
    if blocked.coordinator.state.composition.active {
        _ = blocked.choose()
        blocked.pump()
    }
    verify(blocked.editor.inserted.isEmpty && blocked.coordinator.state.composition.active, "no blind retry")
}

private func verifyCompositionKeys() {
    let modes: [(MigalaInputMode, String)] = [(.t9Shuangpin, "8146"), (.t9Quanpin, "94664486"),
                                            (.fourteenQuanpin, "zhongguo"), (.fourteenXiaohe, "CAGO"),
                                            (.xiaohe, "vsgo"), (.qwertyQuanpin, "zhongguo")]
    for (mode, code) in modes {
        for action in [KeyboardAction.text(" "), .enter, .text("，"), .text("（）", cursorInsidePair: true)] {
            let h = OrderingHarness(mode: mode)
            h.input(code)
            h.coordinator.accept(action)
            h.pump()
            let raw = action == .enter && mode == .qwertyQuanpin
            let pair = action == .text("（）", cursorInsidePair: true)
            let suffix = pair ? "（" : (action == .text("，") ? "，" : "")
            verify(h.editor.before == "已有" + (raw ? code : "中国") + suffix && h.editor.after == (pair ? "）" : ""), "commit \(mode) \(action)")
            verify(frequency(h, "中国") == (raw ? 0 : 1), "learn \(mode) \(action)")
        }
    }
    for action in [KeyboardAction.text(" "), .enter, .text("，")] {
        let grouped = OrderingHarness(mode: .fourteenQuanpin)
        grouped.input("v")
        grouped.pump()
        verify(grouped.coordinator.state.composition.active && grouped.coordinator.state.composition.candidates.isEmpty,
              "empty 14-key fixture")
        grouped.coordinator.accept(action)
        grouped.pump()
        verify(grouped.editor.before == (action == .text("，") ? "已有，" : "已有") && !grouped.coordinator.state.composition.active,
              "empty 14-key \(action)")
        let h = OrderingHarness(mode: .qwertyQuanpin)
        h.input("v")
        h.pump()
        verify(h.coordinator.state.composition.candidates.isEmpty, "empty v fixture")
        h.coordinator.accept(action)
        h.pump()
        verify(h.editor.before == (action == .text("，") ? "已有v，" : "已有v"), "empty full pinyin \(action)")
    }

    let fragmented = OrderingHarness(mode: .xiaohe)
    fragmented.input("vsgo")
    fragmented.pump()
    _ = fragmented.choose("中")
    fragmented.pump()
    let visible = fragmented.coordinator.state.composition.candidates.first!.text
    fragmented.coordinator.accept(.text("！"))
    fragmented.pump()
    verify(fragmented.editor.before == "已有中" + visible + "！" && frequency(fragmented, "中" + visible) == 1,
           "segmented selection before punctuation teaches one phrase")
    let rejectedPair = OrderingHarness(mode: .xiaohe)
    rejectedPair.editor.acceptedCharacters = 0
    rejectedPair.coordinator.accept(.text("（）", cursorInsidePair: true))
    verify(rejectedPair.editor.before == "已有", "rejected pair must not move cursor")
}

private func verifyLearningReadback() {
    for (left, right, kind) in [("已有", "", "end"), ("前", "后", "middle"), ("", "", "empty"),
                                ("", "后", "start"), ("前", "", "hidden"), ("前", "", "refused"), ("前", "", "suffixChanged")] {
        let h = OrderingHarness(mode: .xiaohe)
        h.editor.nilAtEdges = true
        h.editor.before = left
        h.editor.after = right
        h.coordinator.start(editor: h.editor)
        if kind == "hidden" { h.editor.onInsert = { [weak h] in h?.editor.unreadable = true } }
        if kind == "suffixChanged" { h.editor.onInsert = { [weak h] in h?.editor.after = "外" } }
        if kind == "refused" { h.editor.acceptedCharacters = 0 }
        h.input("vsgo")
        h.coordinator.accept(.text(" "))
        h.pump()
        verify(frequency(h, "中国") == (["hidden", "refused", "suffixChanged"].contains(kind) ? 0 : 1), "readback \(kind)")
    }
    let optOut = OrderingHarness(mode: .xiaohe, allowLearning: false)
    optOut.input("vsgo")
    optOut.pump()
    _ = optOut.choose()
    optOut.editor.route = EditorRoute(allowLearning: true)
    optOut.pump()
    verify(frequency(optOut, "中国") == 0, "selection made while learning disabled")
    let noLearn = OrderingHarness(mode: .t9Shuangpin, allowLearning: false)
    noLearn.input("8146")
    noLearn.coordinator.accept(.text("。"))
    noLearn.pump()
    verify(noLearn.editor.before == "已有中国。" && frequency(noLearn, "中国") == 0, "punctuation honors learning opt-out")
    let voice = OrderingHarness(mode: .xiaohe)
    voice.coordinator.commitDictation("听写文本")
    voice.pump()
    verify(voice.editor.before == "已有听写文本" && frequency(voice, "听写文本") == 0, "dictation never learns")
    let number = OrderingHarness(mode: .xiaohe)
    number.editor.route = EditorRoute(panel: MigalaPanels.number, allowChinese: false)
    number.coordinator.start(editor: number.editor)
    number.editor.reads = 0
    number.coordinator.commitDictation("尾句")
    number.pump()
    verify(frequency(number, "尾句") == 0, "no dictation learning on number panel")
    let partial = OrderingHarness(mode: .xiaohe)
    partial.editor.acceptedCharacters = 0
    partial.editor.before = ""
    partial.editor.nilAtEdges = true
    partial.coordinator.start(editor: partial.editor)
    partial.input("vsgo")
    partial.pump()
    _ = partial.choose("中")
    partial.pump()
    partial.editor.acceptedCharacters = nil
    _ = partial.choose("国")
    partial.pump()
    verify(frequency(partial, "中国") == 0, "rejected first segment cannot teach whole phrase")

    let delayedSegment = OrderingHarness(mode: .xiaohe)
    delayedSegment.input("vsgo")
    delayedSegment.pump()
    delayedSegment.editor.withholdReadback = true
    _ = delayedSegment.choose("中")
    delayedSegment.pump()
    delayedSegment.editor.before += "中"
    delayedSegment.editor.withholdReadback = false
    delayedSegment.coordinator.textDidChangeExternally()
    _ = delayedSegment.choose("国")
    delayedSegment.pump()
    verify(delayedSegment.editor.before == "已有中国" && frequency(delayedSegment, "中国") == 0,
          "acknowledged late segment cannot teach phrase")
    let firstDenied = OrderingHarness(mode: .xiaohe)
    firstDenied.input("vsgo")
    firstDenied.pump()
    firstDenied.editor.acceptedCharacters = 0
    _ = firstDenied.choose("中")
    firstDenied.pump()
    firstDenied.editor.acceptedCharacters = nil
    _ = firstDenied.choose("国")
    firstDenied.pump()
    verify(firstDenied.editor.before == "已有国" && frequency(firstDenied, "中国") == 0, "rejected split prefix never learns")
    let transient = OrderingHarness(mode: .xiaohe)
    transient.input("vsgo")
    transient.pump()
    transient.editor.onInsert = { [weak transient] in transient?.editor.unreadable = true }
    _ = transient.choose("中")
    transient.pump()
    transient.editor.onInsert = nil
    transient.editor.unreadable = false
    transient.coordinator.textDidChangeExternally()
    verify(frequency(transient, "中国") == 0, "hidden first segment cannot teach phrase")

    let noSelection = OrderingHarness(mode: .xiaohe)
    noSelection.input("vsgo")
    noSelection.pump()
    noSelection.editor.after = "右侧"
    noSelection.coordinator.textDidChangeExternally()
    noSelection.editor.onInsert = { [weak noSelection] in noSelection?.editor.selection = "无法确认" }
    noSelection.coordinator.accept(.text("，"))
    noSelection.pump()
    verify(noSelection.editor.inserted == ["中国"] && frequency(noSelection, "中国") == 0, "selection changed during commit")
    let silent = OrderingHarness(mode: .xiaohe)
    silent.editor.before = String(repeating: "中国", count: 24)
    silent.editor.readWindow = 48
    silent.coordinator.start(editor: silent.editor)
    silent.editor.acceptedCharacters = 0
    silent.input("vsgo")
    silent.coordinator.accept(.text(" "))
    silent.pump()
    verify(frequency(silent, "中国") == 0, "unchanged sliding text cannot prove insertion")
    let refusedFollowup = OrderingHarness(mode: .xiaohe)
    refusedFollowup.input("vsgo")
    refusedFollowup.editor.acceptedCharacters = 0
    refusedFollowup.coordinator.accept(.text("，"))
    refusedFollowup.pump()
    verify(refusedFollowup.editor.inserted == ["中国", "，"] && frequency(refusedFollowup, "中国") == 0,
           "refused punctuation sequence never teaches the selected word")
    let alternateReadback = OrderingHarness(mode: .xiaohe)
    alternateReadback.editor.nilAtEdges = true
    alternateReadback.coordinator.start(editor: alternateReadback.editor)
    alternateReadback.input("vsgo")
    alternateReadback.pump()
    alternateReadback.editor.nilAtEdges = false
    _ = alternateReadback.choose()
    alternateReadback.pump()
    verify(alternateReadback.editor.before == "已有中国" && frequency(alternateReadback, "中国") == 1,
          "nil and empty suffix represent same edge between keys")
    let doubleEntry = OrderingHarness(mode: .xiaohe)
    doubleEntry.input("vsgo")
    doubleEntry.pump()
    let first = doubleEntry.coordinator.state.composition.candidates.first!
    doubleEntry.coordinator.accept(.select(index: 0, candidate: first))
    doubleEntry.coordinator.accept(.select(index: 0, candidate: first))
    doubleEntry.pump()
    verify(doubleEntry.editor.inserted == ["中国"] && frequency(doubleEntry, "中国") == 1, "rapid double selection learns once")
    let stalePair = OrderingHarness(mode: .xiaohe)
    stalePair.editor.nilAtEdges = true
    stalePair.editor.before = ""
    stalePair.coordinator.start(editor: stalePair.editor)
    stalePair.editor.withholdReadback = true
    stalePair.input("vsgo")
    stalePair.coordinator.accept(.text("。"))
    stalePair.pump()
    verify(stalePair.editor.inserted == ["中国", "。"] && frequency(stalePair, "中国") == 0,
          "delayed empty proxy punctuation")

    let staleEnglish = OrderingHarness(mode: .xiaohe)
    staleEnglish.coordinator.accept(.switchPanel(MigalaPanels.english))
    staleEnglish.coordinator.accept(.text("d"))
    staleEnglish.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    staleEnglish.editor.reads = 0
    staleEnglish.pump()
    verify(staleEnglish.editor.reads == 0 && !staleEnglish.coordinator.state.composition.active,
           "hide English suggestions during private transition")
    let english = OrderingHarness(mode: .xiaohe)
    english.coordinator.accept(.switchPanel(MigalaPanels.english))
    for ch in "dont" { english.coordinator.accept(.text(String(ch))) }
    english.pump()
    english.editor.acceptedCharacters = 0
    verify(english.choose("don't") == "don't", "English replacement available")
    english.pump()
    verify(frequency(english, "don't") == 0, "rejected English replacement")
}

private func verifyEngineRetry() {
    let host = OrderingHarness(mode: .xiaohe)
    let retryWorker = DispatchQueue(label: "verify.engine.retry")
    let retryMain = ControlledMainQueue()
    var attempts = 0
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let dict = root.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
    let retry = InputSessionCoordinator(engineFactory: {
        attempts += 1
        if attempts <= 2 { return nil }
        let native = MigalaCoreBridge(dictPath: dict, userDictPath: host.dictionaryPath)
        if attempts == 3 { native?.close() }
        return native
    }, worker: retryWorker, postToMain: { retryMain.append($0) }, onRender: { _, _ in })
    retry.start(editor: host.editor)
    for attempt in 1...3 {
        retry.accept(.digit(8))
        retryWorker.sync {}
        while retryMain.runNext() { retryWorker.sync {} }
        if attempt < 3 { verify(!retry.state.notice.isEmpty, "engine failure feedback \(attempt)") }
    }
    verify(retry.state.composition.preedit == "8" && attempts == 4, "reopen after mode failure")
    retry.finish()
    retryWorker.sync {}
}

private func verifyQueuedCaretChanges() {
    let editBetween = OrderingHarness(mode: .xiaohe)
    editBetween.input("vsgo")
    editBetween.pump()
    editBetween.editor.before = "变化"
    editBetween.coordinator.accept(.text("，"))
    editBetween.pump()
    verify(editBetween.editor.inserted.isEmpty && editBetween.coordinator.state.composition.active, "stale punctuation does not write")
    editBetween.coordinator.accept(.text("，"))
    editBetween.pump()
    verify(editBetween.editor.before == "变化中国，" && frequency(editBetween, "中国") == 1, "explicit punctuation retry")
    let staleSpace = OrderingHarness(mode: .xiaohe)
    staleSpace.input("vsgo")
    staleSpace.coordinator.accept(.text(" "))
    staleSpace.editor.before = "新位置"
    staleSpace.coordinator.textDidChangeExternally()
    staleSpace.pump()
    verify(staleSpace.coordinator.state.composition.preedit == "vsgo" && staleSpace.editor.inserted.isEmpty,
          "preserve pending letters but discard stale space")
    let pendingCode = OrderingHarness(mode: .xiaohe)
    pendingCode.input("vsgo")
    pendingCode.editor.before = "新位置"
    pendingCode.coordinator.textDidChangeExternally()
    pendingCode.pump()
    verify(pendingCode.coordinator.state.composition.preedit == "vsgo" && pendingCode.editor.inserted.isEmpty,
          "host move during first code key")
    let movedAfterWrite = OrderingHarness(mode: .xiaohe)
    movedAfterWrite.input("vsgo")
    movedAfterWrite.editor.onInsert = { [weak movedAfterWrite] in movedAfterWrite?.editor.after = "发生变化" }
    movedAfterWrite.coordinator.accept(.text("，"))
    movedAfterWrite.pump()
    verify(movedAfterWrite.editor.inserted == ["中国"] && frequency(movedAfterWrite, "中国") == 0,
          "host moves while inserting, refuse trailing punctuation")
    let movedAfterRaw = OrderingHarness(mode: .qwertyQuanpin)
    movedAfterRaw.input("v")
    movedAfterRaw.pump()
    movedAfterRaw.editor.onInsert = { [weak movedAfterRaw] in movedAfterRaw?.editor.after = "宿主移动" }
    movedAfterRaw.coordinator.accept(.text("，"))
    movedAfterRaw.pump()
    verify(movedAfterRaw.editor.inserted == ["v"] && !movedAfterRaw.coordinator.state.notice.isEmpty,
           "host moves while inserting raw pinyin, refuse trailing punctuation")
    let typed = OrderingHarness(mode: .xiaohe)
    typed.input("vs")
    typed.pump()
    typed.editor.before = "移动"
    typed.input("go")
    typed.pump()
    verify(typed.coordinator.state.composition.preedit == "vsgo" && typed.editor.inserted.isEmpty, "retain fresh keys after move")
    let leftDocument = OrderingHarness(mode: .xiaohe)
    leftDocument.input("vsgo")
    leftDocument.pump()
    _ = leftDocument.choose()
    leftDocument.editor.isCurrentDocument = false
    leftDocument.pump()
    verify(leftDocument.editor.inserted.isEmpty, "detached selection must not write")
    leftDocument.editor.isCurrentDocument = true
    _ = leftDocument.choose()
    leftDocument.pump()
    verify(leftDocument.editor.inserted == ["中国"], "recover after transient document mismatch")
}

private func verifyPrivateTransitions() {
    let privateBefore = OrderingHarness(mode: .xiaohe)
    privateBefore.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    privateBefore.coordinator.start(editor: privateBefore.editor)
    privateBefore.editor.reads = 0
    privateBefore.coordinator.accept(.switchPanel(MigalaPanels.phrases))
    privateBefore.coordinator.accept(.text("私密短语"))
    privateBefore.pump()
    verify(privateBefore.editor.inserted.isEmpty && privateBefore.editor.reads == 0, "private input suppresses stale Chinese literals")
    let secret = OrderingHarness(mode: .xiaohe)
    secret.input("vsgo")
    secret.pump()
    _ = secret.choose("中国")
    secret.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    secret.editor.reads = 0
    secret.pump()
    verify(secret.editor.inserted.isEmpty && secret.editor.reads == 0, "route turned private")

    let englishPrivacy = OrderingHarness(mode: .xiaohe)
    englishPrivacy.coordinator.accept(.switchPanel(MigalaPanels.english))
    englishPrivacy.coordinator.accept(.text("d"))
    englishPrivacy.pump()
    englishPrivacy.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    englishPrivacy.editor.reads = 0
    englishPrivacy.coordinator.accept(.text("e"))
    verify(englishPrivacy.editor.reads == 0, "no context after private transition")
    let changedPrivacy = OrderingHarness(mode: .xiaohe)
    changedPrivacy.input("v")
    changedPrivacy.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    changedPrivacy.editor.reads = 0
    changedPrivacy.pump()
    verify(changedPrivacy.editor.reads == 0 && !changedPrivacy.coordinator.state.composition.active, "private while decoding")
    let privateCode = OrderingHarness(mode: .xiaohe)
    privateCode.input("vsgo")
    privateCode.pump()
    privateCode.editor.reads = 0
    privateCode.editor.route = EditorRoute(privateInput: true)
    privateCode.coordinator.textDidChangeExternally()
    privateCode.coordinator.accept(.text("x"))
    privateCode.pump()
    verify(privateCode.editor.reads == 0 && privateCode.editor.before == "已有x" && !privateCode.coordinator.state.allowChinese,
           "private flag overrides default route flags")
    let password = OrderingHarness(mode: .xiaohe)
    password.editor.route = EditorRoute(panel: MigalaPanels.english, allowChinese: false, allowLearning: false, privateInput: true)
    password.coordinator.start(editor: password.editor)
    password.editor.reads = 0
    password.coordinator.accept(.switchPanel(MigalaPanels.chinese))
    password.coordinator.accept(.editCommand(.up))
    password.coordinator.commitDictation("听写文本")
    password.pump()
    verify(password.editor.reads == 0 && password.editor.inserted.isEmpty && !password.coordinator.permitsVoice &&
          !MigalaPanels.isChinese(password.coordinator.panel), "private panel cannot switch to Chinese")
}

private func verifySlidingPunctuation() {
    for window in [16, 48, 64] {
        let h = OrderingHarness(mode: .t9Shuangpin)
        let prefix = String(repeating: "前", count: 70)
        h.editor.before = prefix
        h.editor.readWindow = window
        h.coordinator.start(editor: h.editor)
        h.input("8146")
        h.coordinator.accept(.text("，"))
        h.pump()
        verify(h.editor.before == prefix + "中国，" && frequency(h, "中国") == 1,
               "sliding \(window) preserves punctuation and confirmed learning")
    }
    let h = OrderingHarness(mode: .t9Shuangpin, allowLearning: false)
    h.editor.readWindow = 48
    for _ in 0..<22 {
        h.input("8146")
        h.coordinator.accept(.text("，"))
        h.coordinator.accept(.switchPanel(MigalaPanels.number))
        h.coordinator.accept(.text("3"))
        h.coordinator.accept(.backspace)
        h.coordinator.accept(.returnPanel)
        h.pump()
    }
    verify(h.editor.before == "已有" + String(repeating: "中国，", count: 22), "rolling 48-character boundary")
}

private func verifyRapidMixedInput() {
    let h = OrderingHarness(mode: .xiaohe, allowLearning: false)
    h.worker.suspend()
    for _ in 0..<60 {
        h.input("vsgo")
        h.coordinator.accept(.text(" "))
        h.coordinator.accept(.text("，"))
        h.coordinator.accept(.switchPanel(MigalaPanels.number))
        h.coordinator.accept(.text("1"))
        h.coordinator.accept(.text("2"))
        h.coordinator.accept(.backspace)
        h.coordinator.accept(.returnPanel)
    }
    h.worker.resume()
    h.pump(limit: 660)
    verify(h.editor.before == "已有" + String(repeating: "中国，1", count: 60) && h.editor.deletionCount == 60,
           "660 rapid mixed actions preserve exact text and order")
    print("  PASS 660 rapid mixed actions")
}

func verifySharedDailyInputs() {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = root.appendingPathComponent("crates/migala-core/tests/data")
    let daily = try! String(contentsOf: data.appendingPathComponent("daily.tsv"), encoding: .utf8).split(separator: "\n")
    let extended = try! String(contentsOf: data.appendingPathComponent("extended.tsv"), encoding: .utf8).split(separator: "\n")
    verify(daily.count == 35, "shared daily input count")
    verify(extended.count == 92, "shared extended input count")
    let sets = [("daily", daily), ("train", extended.filter { $0.hasSuffix("\ttrain") }),
                ("holdout", extended.filter { $0.hasSuffix("\tholdout") })]
    for (dataset, lines) in sets {
        if dataset != "daily" { verify(lines.count == 46, "extended split \(dataset)") }
        verifyCandidateSet(lines, dataset: dataset, root: root)
    }
}

private func verifyCandidateSet(_ lines: [Substring], dataset: String, root: URL) {
    let dictionary = root.appendingPathComponent("shared-assets/dicts/sys_dict.bin").path
    let modes: [String: MigalaInputMode] = ["q": .qwertyQuanpin, "abbr": .qwertyQuanpin, "mix": .qwertyQuanpin,
                                            "t": .t9Quanpin, "s": .t9Shuangpin, "x": .xiaohe, "f": .fourteenQuanpin]
    let categories: Set<String> = ["digraph", "initial", "mix", "collision"]
    let daily = dataset == "daily"
    var top = 0
    var topFive = 0
    var missing = [String]()
    for line in lines {
        let fields = line.split(separator: "\t").map(String.init)
        guard fields.count == (daily ? 3 : 4),
              let mode = daily ? modes[fields[0]] : (categories.contains(fields[0]) ? MigalaInputMode.qwertyQuanpin : nil) else {
            verify(false, "Malformed daily input \(line)")
            return
        }
        let keys = fields[1]
        let target = fields[2]
        let h = OrderingHarness(mode: mode, allowLearning: false)
        h.editor.before = ""
        h.coordinator.start(editor: h.editor)
        let native = MigalaCoreBridge(dictPath: dictionary, userDictPath: h.directory.appendingPathComponent("reference.tsv").path)!
        verify(native.setMode(mode), "native mode \(line)")
        for key in keys { verify(native.inputKeyDeferred(key), "native key \(key) for \(line)") }
        h.input(keys)
        h.pump()
        let candidates = h.coordinator.state.composition.candidates
        let reference = native.snapshot()!.composition.candidates
        verify(!reference.isEmpty && candidates == reference, "coordinator candidate ordering \(line)")
        // Compare actual first-choice delivery even if the dictionary misses the intended word.
        let rank = reference.firstIndex { $0.text == target }
        let index = rank ?? 0
        if rank == nil {
            if daily { verify(false, "missing daily target \(line)") }
            missing.append("\(keys) → \(reference[index].text) (expected \(target))")
        }
        if rank == 0 { top += 1 }
        if let rank, rank < 5 { topFive += 1 }
        let firstFive = candidates.prefix(5).map(\.text)
        if keys == "zsh" {
            verify(firstFive.contains("这是") && firstFive.contains("早上好"), "zsh first five")
        }
        if keys == "dakaigps" { verify(candidates.first?.text == "打开GPS", "mixed GPS first choice") }
        let position = rank.map { $0 + 1 } ?? 0
        let steps = position == 0 ? 0 : keys.count + 1 + (position > 5 ? 1 : 0)
        print(["TSV", dataset, fields[0], keys, target, String(position), String(steps), firstFive.joined(separator: "|")].joined(separator: "\t"))
        verify(native.selectCandidateDeferred(index), "native selection \(line)")
        let result = native.snapshot()
        verify(result?.committedText == reference[index].text, "native commit \(line)")
        if rank != nil { verify(result?.composition.active == false, "unconsumed daily input \(line)") }
        h.coordinator.accept(.select(index: index, candidate: candidates[index]))
        h.pump()
        verify(h.editor.inserted == [reference[index].text] && h.editor.before == result?.committedText &&
               h.coordinator.state.composition.preedit == result?.composition.preedit,
               "daily coordinator commit \(line)")
    }
    if daily {
        verify(missing.isEmpty, "missing daily targets \(missing)")
        verify(top >= 28 && topFive == 35, "daily first and top-five choices")
    }
    print("  PASS \(lines.count) shared \(dataset) inputs, \(top) first choices, \(topFive) top five, native rank and commit, missing \(missing)")
}

private func verifyUnreadableBursts() {
    let h = OrderingHarness(mode: .xiaohe)
    h.editor.unreadable = true
    h.coordinator.start(editor: h.editor)
    h.editor.onInsert = { [weak h] in h?.coordinator.textDidChangeExternally() }
    h.pump()
    h.coordinator.accept(.backspace)
    h.coordinator.accept(.mixed("A"))
    h.coordinator.accept(.mixed("7"))
    h.coordinator.accept(.text("，"))
    h.input("vsgo")
    h.pump()
    verify(h.choose("中国") == "中国", "unreadable host candidate")
    h.pump()
    verify(h.editor.before == "已A7，中国" && h.editor.deletionCount == 1 &&
           h.editor.inserted == ["A", "7", "，", "中国"], "unreadable host after backspace, exact dispatches")
    verify(h.coordinator.state.notice.isEmpty && frequency(h, "中国") == 0, "unreadable host no learning or blocked input")

    // Hold the worker so each key after the first letter is queued behind pending decoding.
    h.worker.suspend()
    for _ in 0..<64 {
        h.input("vsgo")
        h.coordinator.accept(.text(" "))
        h.coordinator.accept(.mixed("X"))
        h.coordinator.accept(.backspace)
        h.coordinator.accept(.mixed("B"))
        h.coordinator.accept(.mixed("8"))
        h.coordinator.accept(.text("！"))
    }
    h.worker.resume()
    h.pump(limit: 1280)
    verify(h.editor.before == "已A7，中国" + String(repeating: "中国B8！", count: 64), "640 unreadable host actions")
    let writes = Array(repeating: ["中国", "X", "B", "8", "！"], count: 64).flatMap { $0 }
    verify(h.editor.deletionCount == 65 && h.editor.inserted.dropFirst(4).elementsEqual(writes), "unreadable host exactly once")
    verify(frequency(h, "中国") == 0 && h.coordinator.state.notice.isEmpty, "no learning while unreadable")
    h.worker.suspend()
    h.input("vsgo")
    h.coordinator.accept(.text("，"))
    h.coordinator.accept(.mixed("C"))
    let other = VerifyMockEditor()
    h.coordinator.start(editor: other)
    h.worker.resume()
    h.pump()
    verify(other.inserted.isEmpty && h.editor.inserted.count == writes.count + 4, "cancel pending writes on editor change")
    print("  PASS unreadable host backspace, letter, digit, punctuation, candidate, 640 queued operations, document switch")
}

private func verifyReadingTouches() {
    let h = OrderingHarness(mode: .fourteenXiaohe, allowLearning: false)
    let layout = KeyboardLayoutEngine()
    let panel = h.coordinator.panel
    var viewport = CandidateViewport()
    func render() -> [LayoutKey] {
        let keys = layout.build(panel: panel, width: 320, height: 266, state: h.coordinator.state,
                                expanded: viewport.expanded, sideOffset: viewport.sideOffset,
                                stripOffset: viewport.stripOffset, gridOffset: viewport.gridOffset,
                                candidateWidth: { _ in 56 })
        viewport.constrain(to: layout)
        return keys
    }
    func tap(_ label: String, at point: CGPoint? = nil) {
        let keys = render()
        guard let key = keys.first(where: { $0.label == label }),
              let hit = KeyboardLayoutEngine.hitTest(point ?? CGPoint(x: key.bounds.midX, y: key.bounds.midY), in: keys),
              hit == key else {
            verify(false, "Expected 320 pt target \(label)")
            return
        }
        if hit.control == "expand" {
            viewport.toggle()
            return
        }
        guard let action = hit.action else { verify(false, "Inactive \(label)"); return }
        let before = h.coordinator.state
        viewport.willSend(action, mode: .fourteenXiaohe)
        h.coordinator.accept(action)
        h.pump()
        viewport.update(from: before, panel: panel, to: h.coordinator.state, panel: h.coordinator.panel)
    }
    for label in ["BN", "UI", "GH", "CV", "∨", "∧", "∨", "ni"] { tap(label) }
    verify(viewport.expanded && h.coordinator.state.composition.locks[0] == "ni" && h.editor.inserted.isEmpty,
           "reading touch locks without committing or closing the grid")
    tap("hao")
    verify(viewport.expanded && h.coordinator.state.composition.locks[1] == "hao", "lock the second reading")
    tap("你好")
    verify(h.editor.inserted == ["你好"] && viewport == CandidateViewport(), "14-key target commits once")
    for label in ["BN", "UI", "∨", "ni"] { tap(label) }
    tap("∧")
    verify(!viewport.expanded && h.coordinator.state.composition.locks[0] == "ni", "manual collapse preserves reading")
    let first = h.coordinator.state.composition.candidates[0].text
    tap(first, at: CGPoint(x: 2, y: 5))
    verify(h.editor.inserted == ["你好", first] && viewport == CandidateViewport(), "leading header commits first candidate")
    for expanded in [false, true] {
        for label in ["BN", "UI", "GH", "CV", "∨"] { tap(label) }
        for slot in 0...1 {
            guard let choice = h.coordinator.state.composition.pinyinChoices.first else {
                verify(false, "Missing reading")
                return
            }
            tap(choice.spelling)
            verify(choice.slot == slot && h.coordinator.state.composition.locks[slot] == choice.spelling && viewport.expanded,
                   "first visible reading advances within the grid")
        }
        if !expanded { tap("∧") }
        verify(!render().contains { $0.label == "分词" }, "no split key while composing")
        tap("清空")
        let cleared = h.coordinator.state.composition
        verify(!cleared.active && cleared.locks.isEmpty && cleared.candidates.isEmpty && cleared.pinyinChoices.isEmpty,
               "clear resets composition and reading filters")
        verify(viewport == CandidateViewport() && h.editor.inserted == ["你好", first], "clear exits without writing")
    }
    h.input("nihc")
    h.pump()
    tap("∨")
    let before = h.coordinator.state
    _ = h.choose("你")
    h.pump()
    viewport.update(from: before, panel: panel, to: h.coordinator.state, panel: panel)
    verify(viewport.expanded && h.coordinator.state.composition.preedit == "hc", "partial 14-key commit keeps grid")
    tap("好")
    verify(!viewport.expanded && h.editor.inserted.suffix(2) == ["你", "好"], "last segment closes grid")
    print("  PASS 320 pt 14-key hits, consecutive readings, clear and candidate commit")
}

private func verifyPartialSelectionViewport() {
    let t9 = OrderingHarness(mode: .t9Shuangpin)
    t9.input(String(repeating: "8146", count: 4))
    t9.pump()
    var grid = CandidateViewport()
    grid.toggle()
    let t9Panel = t9.coordinator.panel
    for remaining in (0...3).reversed() {
        let state = t9.coordinator.state
        let candidates = state.composition.candidates
        guard let index = candidates.firstIndex(where: { $0.text == "中国" }) else {
            verify(false, "missing 中国 segment")
            return
        }
        let action = KeyboardAction.select(index: index, candidate: candidates[index])
        grid.willSend(action, mode: .t9Shuangpin)
        verify(grid.expanded, "stay in grid while selecting 中国")
        t9.coordinator.accept(action)
        t9.pump()
        let next = t9.coordinator.state
        grid.update(from: state, panel: t9Panel, to: next, panel: t9Panel)
        verify(next.composition.preedit == String(repeating: "8146", count: remaining), "consume one 中国")
        verify(grid.expanded == (remaining > 0), "close grid only after last segment")
    }
    verify(t9.editor.inserted == Array(repeating: "中国", count: 4), "one insert per segment")

    let h = OrderingHarness(mode: .xiaohe)
    h.input("vsgo")
    h.pump()
    let before = h.coordinator.state
    var viewport = CandidateViewport()
    viewport.toggle()
    let layout = KeyboardLayoutEngine()
    _ = layout.build(panel: h.coordinator.panel, width: 320, height: 266, state: before, expanded: true,
                     candidateWidth: { _ in 56 })
    viewport.scroll(.gridScroll, by: -95, in: layout)
    viewport.scroll(.stripScroll, by: -38, in: layout)
    _ = h.choose("中")
    h.pump()
    let after = h.coordinator.state
    let panel = h.coordinator.panel
    verify(after.composition.preedit == "go" && after.partialSelectionId != before.partialSelectionId,
           "engine partial selection distinguished from deletion")
    viewport.update(from: before, panel: panel, to: after, panel: panel)
    verify(viewport.expanded && viewport.gridOffset == 95 && viewport.stripOffset == 38, "engine preserves partial viewport")
    h.coordinator.accept(.backspace)
    h.pump()
    viewport.update(from: after, panel: panel, to: h.coordinator.state, panel: panel)
    verify(viewport == CandidateViewport(), "backspace after partial selection resets both offsets")
    print("  PASS real partial selection keeps candidate position until next backspace")
}

func verifyCoordinatorOrdering() {
    verifyReadingTouches()
    verifyPartialSelectionViewport()
    verifyUnreadableBursts()
    verifySlidingPunctuation()
    verifyCommitRecovery()
    verifyCompositionKeys()
    verifyLearningReadback()
    verifyEngineRetry()
    verifyQueuedCaretChanges()
    verifyPrivateTransitions()
    print("  PASS position rollback, native selection, engine retry, exact learning and nil edges")
    verifyRapidMixedInput()
    verifyComposedPeriod()
    verifySymbolInput()
    verifyCursorDrag()
    verifyInsertionAcknowledgements()
    verifyMixedDelivery()
    verifyCandidateVersions()
    verifyPreciseDoubleReadings()
    verifyLatePredictionAfterWrite()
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
