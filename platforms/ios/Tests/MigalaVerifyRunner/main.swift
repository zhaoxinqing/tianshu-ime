import CoreGraphics
import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice
import MigalaUI

@inline(__always)
func verify(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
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

final class VerifyMockEditor: MigalaEditorClient {
    var route: EditorRoute
    var before: String = ""
    var after: String = ""
    var selection: String?
    var inserted: [String] = []
    var deletionCount = 0
    var acceptedCharacters: Int?
    var readWindow: Int?
    var withholdReadback = false
    var missingSuffix = false
    var unreadable = false
    var onInsert: (() -> Void)?

    init(route: EditorRoute = EditorRoute()) {
        self.route = route
    }

    func documentContextBeforeInput() -> String? {
        if unreadable { return nil }
        return readWindow.map { String(before.suffix($0)) } ?? before
    }
    func documentContextAfterInput() -> String? { missingSuffix || unreadable ? nil : after }
    func selectedText() -> String? { selection }
    func insertText(_ text: String) {
        inserted.append(text)
        if !withholdReadback { before += String(text.prefix(acceptedCharacters ?? text.count)) }
        onInsert?()
    }
    func deleteBackward() {
        deletionCount += 1
        if !withholdReadback && !before.isEmpty { before.removeLast() }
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
        case .lineStart, .up: adjustTextPosition(byCharacterOffset: -before.count)
        case .lineEnd, .down: adjustTextPosition(byCharacterOffset: after.count)
        default: break
        }
    }
}

private final class SyntheticCapture: PcmCaptureSource, @unchecked Sendable {
    private var callback: (@Sendable ([Int16]) -> Void)?
    private(set) var started = false

    func start(onFrame: @escaping @Sendable ([Int16]) -> Void) throws {
        started = true
        callback = onFrame
    }

    func stop() {
        started = false
        callback = nil
    }

    func pushFrames(count: Int, amplitude: Int16 = 6800) {
        guard let callback else { return }
        let frame = (0..<800).map { i -> Int16 in (i % 8 < 4) ? amplitude : -amplitude }
        for _ in 0..<count {
            callback(frame)
        }
    }
}

private final class ScriptedOfflineAsr: AsrEngineProvider, @unchecked Sendable {
    var engineDisplayName: String = "SenseVoice-Small 离线"
    private let lock = NSLock()
    private var mode: VoiceIpcMode = .dictation
    private var onSegment: ((String) -> Void)?
    private(set) var receivedFrames = 0

    func load(modelDirectory: URL?) throws {}
    func selfTest() throws {}

    func start(mode: VoiceIpcMode, onSegment: @escaping (String) -> Void) throws {
        lock.withLock {
            self.mode = mode
            self.onSegment = onSegment
            self.receivedFrames = 0
        }
    }

    func append(samples: [Int16]) {
        var emit: String?
        var handler: ((String) -> Void)?
        lock.withLock {
            receivedFrames += 1
            if mode == .dictation {
                if receivedFrames == 3 {
                    emit = "今天天气真不错"
                    handler = onSegment
                } else if receivedFrames == 6 {
                    emit = "我们下午三点开会"
                    handler = onSegment
                }
            }
        }
        if let emit, let handler { handler(emit) }
    }

    func finish() -> String {
        lock.withLock {
            (mode == .pushToTalk && receivedFrames > 0) ? "好的收到马上处理" : ""
        }
    }

    func cancel() { lock.withLock { onSegment = nil } }
    func close() { cancel() }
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

    print("[1/5] Verifying MigalaCoreBridge (T9 Shuangpin, 26-Key Qwerty, Super Jianpin, Mixed EN, Predictions)...")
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

    bridge.clear()
    verify(bridge.setContext(nil), "Clear context for the stroke probe")
    for ch in "4694" { bridge.inputKeyDeferred(ch) }
    guard let meeting = bridge.snapshot()?.composition else { verify(false, "Missing stroke probe composition"); return }
    let strokeLayout = KeyboardLayoutEngine()
    func strokeKeys(_ composition: Composition, filter: StrokeFilter = StrokeFilter(), expanded: Bool = true,
                  panel: String = MigalaPanels.chinese, width: CGFloat = 320, height: CGFloat = 266,
                  settings: KeyboardSettings = KeyboardSettings(), voiceStatus: String = "") -> [LayoutKey] {
        strokeLayout.build(panel: panel, width: width, height: height,
                         state: KeyboardUiState(composition: composition, settings: settings, voiceStatus: voiceStatus),
                         expanded: expanded, strokeFilter: filter, candidateWidth: { _ in 56 })
    }
    func selections(_ keys: [LayoutKey], _ gesture: KeyGestureKind = .gridScroll) -> [(Int, Candidate)] {
        keys.compactMap { key in
            guard key.gesture == gesture, case let .select(index, candidate, _) = key.action else { return nil }
            return (index, candidate)
        }
    }
    let clear = StrokeFilter()
    let leftFalling = clear.afterControl("stroke:3", syllables: 2)
    let second = leftFalling.afterControl("stroke:2", syllables: 3)
    let third = second.afterControl("stroke:5", syllables: 3)
    verify(third.strokes == [3, 2, 5], "Strokes accumulate at successive character positions")
    verify(third.afterControl("stroke:3", syllables: 3) == third, "The picker stops at the final character")
    verify(third.afterControl("stroke_undo", syllables: 3) == second, "Undo removes only the last stroke")
    verify(third.afterControl("stroke_clear", syllables: 3) == clear, "Clear resets all strokes")
    verify(!strokeKeys(meeting, filter: leftFalling, expanded: false).contains { $0.control.hasPrefix("stroke") }, "Collapsed candidates have no stroke controls")
    verify(selections(strokeKeys(meeting)).first?.1.text == "回忆", "Unfiltered list preserves rank")
    let meetingKeys = strokeKeys(meeting, filter: leftFalling)
    let filtered = selections(meetingKeys)
    verify(filtered.first?.1.text == "会议", "The first stroke is enough to bring 会议 to the top")
    verify(!filtered.contains { $0.1.text == "回忆" }, "Left-falling stroke filter excludes 回忆")
    verify(selections(meetingKeys, .stripScroll).map { $0.0 } == Array(filtered.prefix(selections(meetingKeys, .stripScroll).count)).map { $0.0 },
           "Strip and grid share candidate order")
    verify(meetingKeys.contains { $0.control == "stroke_undo" && $0.label.hasPrefix("第2字") }, "First stroke advances to the second character")
    let both = leftFalling.afterControl("stroke:4", syllables: 2)
    let bothKeys = strokeKeys(meeting, filter: both)
    let bothFiltered = selections(bothKeys)
    verify(!bothFiltered.contains { ["柜子", "回忆"].contains($0.1.text) }, "Second stroke narrows the first result without bringing back mismatches")
    verify(!bothKeys.contains { $0.control.hasPrefix("stroke:") }, "The final stroke folds the picker into one row")
    guard let (meetingIndex, meetingCandidate) = bothFiltered.first(where: { $0.1.text == "会议" }) else {
        verify(false, "Left-falling stroke grid must contain 会议 at 320pt"); return
    }
    verify(meeting.candidates[meetingIndex] == meetingCandidate, "Filtered grid retains the raw engine index")
    verify(bridge.selectCandidate(meetingIndex), "Select filtered candidate through the native bridge")
    verify(bridge.snapshot()?.committedText == "会议", "Filtered candidate commits 会议")

    for ch in "96" { bridge.inputKey(ch) }
    guard let next = bridge.snapshot()?.composition else { verify(false, "Missing next composition"); return }
    verify(next.pinyinChoices.contains { $0.spelling == "xiong" }, "96 should map xiong in the next word")
    verify(selections(strokeKeys(next, expanded: false), .stripScroll).first?.1 == next.candidates.first,
           "The next word uses the native candidate order")
    bridge.clear()
    verify(bridge.setContext(nil), "Clear context before checking 说服")
    for ch in "8638" { bridge.inputKeyDeferred(ch) }
    guard let persuade = bridge.snapshot()?.composition,
          let rawIndex = persuade.candidates.firstIndex(where: { $0.text == "说服" && $0.pinyin == "shui fu" }) else {
        verify(false, "8638 should contain 说服 with the existing dictionary reading shui fu"); return
    }
    let dot = clear.afterControl("stroke:4", syllables: 2)
    let persuadeFilter = dot.afterControl("stroke:3", syllables: 2)
    let persuadeKeys = strokeKeys(persuade, filter: persuadeFilter)
    let maxGridOffset = strokeLayout.gridLimit
    let resultIndices = [CGFloat.zero, maxGridOffset].flatMap { offset in
        selections(strokeLayout.build(panel: MigalaPanels.chinese, width: 320, height: 266,
                                    state: KeyboardUiState(composition: persuade), expanded: true, gridOffset: offset,
                                    strokeFilter: persuadeFilter, candidateWidth: { _ in 56 })).map { $0.0 }
    }
    verify(persuadeKeys.contains { $0.control == "stroke_clear" } && resultIndices.contains(rawIndex),
           "Text-based filtering selects 说服 regardless of its dictionary reading")
    verify(bridge.selectCandidate(rawIndex), "Select the retained 说服 through the native bridge")
    verify(bridge.snapshot()?.committedText == "说服", "Retained phrase commits 说服")
    bridge.clear()
    verify(bridge.setContext(nil), "Clear context after stroke checks")

    let known = Candidate(text: "会议", pinyin: "hui yi", kind: .word, consumedSyllables: 2)
    let unknown = Candidate(text: "🙂议", pinyin: "yi yi", kind: .word, consumedSyllables: 2)
    let prefix = Candidate(text: "回", pinyin: "hui", kind: .prefix, consumedSyllables: 1)
    let ext = Candidate(text: "X", pinyin: "x", kind: .extension, consumedSyllables: 2)
    let unaligned = Candidate(text: "回忆录", pinyin: "hui yi", kind: .word, consumedSyllables: 2)
    let words = Composition(preedit: "4694", digits: [4, 6, 9, 4], candidates: [unknown, prefix, ext, known, unaligned])
    let filteredWords = strokeKeys(words, filter: leftFalling)
    verify(selections(filteredWords).map { $0.0 } == [3, 0, 4, 1], "Matches precede unknowns, unaligned text and segmented entries")
    verify(selections(filteredWords, .stripScroll).map { $0.0 } == [3, 0, 4, 1], "Strip preserves the same candidate identities")
    verify(filteredWords.contains { $0.control == "stroke:4" }, "The next character can still be filtered")
    let variant = Candidate(text: "会以", pinyin: "hui yi", kind: .word, consumedSyllables: 2)
    let variants = Composition(preedit: "4694", digits: [4, 6, 9, 4], candidates: [variant])
    for key in ["stroke:2", "stroke:5"] {
        verify(selections(strokeKeys(variants, filter: leftFalling.afterControl(key, syllables: 2))).first?.1 == variant,
               "Both first-stroke variants match 以")
    }
    let only = Composition(preedit: "4694", digits: [4, 6, 9, 4], candidates: [known])
    for (width, height, hand) in [(CGFloat(320), CGFloat(240), OneHandedMode.off), (360, 266, .off), (390, 200, .off), (320, 200, .right)] {
        let settings = KeyboardSettings(oneHanded: hand)
        let picker = strokeKeys(only, width: width, height: height, settings: settings)
        let buttons = picker.filter { $0.control.hasPrefix("stroke:") }
        verify(buttons.count == 5, "The picker exposes all five strokes")
        for button in buttons {
            verify(button.bounds.width >= 44 && button.bounds.height == 44, "Stroke targets meet the 44pt touch area")
            for y in [button.bounds.minY + 4, button.bounds.maxY - 4] {
                let point = CGPoint(x: button.bounds.midX, y: y)
                verify(picker.reversed().first { $0.bounds.contains(point) && ($0.clip?.contains(point) ?? true) }?.control == button.control,
                       "A tap near either edge still reaches the stroke button")
            }
        }
        let empty = strokeKeys(only, filter: dot.afterControl("stroke:4", syllables: 2), width: width, height: height, settings: settings)
        verify(selections(empty).isEmpty && selections(empty, .stripScroll).isEmpty, "Known mismatch empties both candidate views")
        verify(empty.first { $0.control == "candidate_grid_background" }?.bounds.minY == 94, "Selected filter uses one row")
        guard let emptyKey = empty.first(where: { $0.control == "stroke_clear_empty" }) else {
            verify(false, "Empty results offer tap to clear"); return
        }
        verify(dot.afterControl(emptyKey.control, syllables: 2) == clear, "Empty results use the same clear action")
    }
    let half = Composition(preedit: "469", digits: [4, 6, 9], candidates: [known])
    for keys in [strokeKeys(half, filter: dot),
                 strokeKeys(only, filter: dot, settings: KeyboardSettings(chineseMode: .t9Quanpin)),
                 strokeKeys(only, filter: dot, panel: MigalaPanels.fullPinyin, settings: KeyboardSettings(chineseMode: .qwertyQuanpin)),
                 strokeKeys(only, filter: dot, panel: MigalaPanels.english)] {
        verify(!keys.contains { $0.control.hasPrefix("stroke") }, "Only complete T9 Shuangpin exposes stroke controls")
        verify(selections(keys).first?.1 == known, "Disabled filtering keeps native candidate order")
    }
    verify(!strokeKeys(only, filter: dot, voiceStatus: "正在识别").contains { $0.control.hasPrefix("stroke") }, "Voice panel hides stroke controls")

    for ch in "8146814681" { verify(bridge.inputKeyDeferred(ch), "Enter the five-slot composition") }
    guard let five = bridge.snapshot()?.composition else { verify(false, "Missing five-slot composition"); return }
    verify(bridge.inputKeyDeferred("4"), "Enter the first key of slot six")
    guard let halfSix = bridge.snapshot()?.composition else { verify(false, "Missing half-code for slot six"); return }
    verify(bridge.inputKeyDeferred("6"), "Enter the second key of slot six")
    guard let six = bridge.snapshot()?.composition else { verify(false, "Missing six-slot composition"); return }
    let retained = StrokeFilter().afterControl("stroke:2", syllables: five.syllableCount)
    verify(halfSix.preservesStrokeFilter(from: five) && six.preservesStrokeFilter(from: halfSix) && six.preservesStrokeFilter(from: five),
           "Delayed digit updates keep an expanded picker whether the half-code snapshot is rendered or skipped")
    verify(!strokeKeys(halfSix, filter: retained).contains { $0.control.hasPrefix("stroke") }
           && strokeKeys(six, filter: retained).contains { $0.control == "stroke_undo" && $0.label.contains("第2字") },
           "The retained stroke becomes visible again when slot six is complete")

    let strokeLabels = ["㇐", "丨", "丿", "丶", "𠃍"]
    let rightHanded = KeyboardSettings(oneHanded: .right)
    let probes = [
        ("8146469458", "中国回忆录", [2, 2, 2, 4, 5]),
        ("814646945891", "中国回忆具有", [2, 2, 2, 4, 2, 1]),
        ("81464694589129", "中国回忆录右边", [2, 2, 2, 4, 5, 1, 5]),
        (String(repeating: "8146", count: 15) + "4694", String(repeating: "中国", count: 15) + "回忆",
         Array(repeating: 2, count: 31) + [4]),
    ]
    for (code, expected, strokes) in probes {
        let length = expected.count
        verify(bridge.clear() && bridge.setContext(nil), "Start a fresh \(length)-slot composition")
        for ch in code.dropLast() { verify(bridge.inputKeyDeferred(ch), "Enter MiGaLa3 digit \(ch)") }
        guard let pending = bridge.snapshot()?.composition, let last = code.last else {
            verify(false, "Missing half-code before slot \(length)"); return
        }
        verify(!strokeKeys(pending, settings: rightHanded).contains { $0.control.hasPrefix("stroke") },
               "A pending half-code does not expose stroke controls")
        verify(bridge.inputKeyDeferred(last), "Complete slot \(length)")
        if length == 32 { verify(bridge.inputKeyDeferred("8"), "Probe the first digit beyond the limit") }
        guard let complete = bridge.snapshot()?.composition else { verify(false, "Missing complete composition"); return }
        guard let raw = complete.candidates.enumerated().first(where: { $0.element.text == expected }) else {
            verify(false, "Missing \(expected) for \(code); got \(complete.candidates.prefix(8).map(\.text))"); return
        }
        verify(complete.preservesStrokeFilter(from: pending) && !pending.preservesStrokeFilter(from: complete)
               && !Composition().preservesStrokeFilter(from: complete) && complete.digits == code.compactMap(\.wholeNumberValue)
               && complete.syllableCount == length && raw.element.consumedSyllables == length,
               "Native digit count and candidate consumption agree at \(length) slots")
        var filter = StrokeFilter()
        for slot in 0..<length {
            let keys = strokeKeys(complete, filter: filter, settings: rightHanded)
            let buttons = keys.filter { $0.control.hasPrefix("stroke:") }
            verify(buttons.map(\.label) == strokeLabels, "All five strokes appear at slot \(slot + 1) of \(length)")
            verify(keys.contains { $0.label.contains("第\(slot + 1)字") }, "Picker identifies the current character")
            let stroke = buttons[strokes[slot] - 1]
            let point = CGPoint(x: stroke.bounds.midX, y: stroke.bounds.midY)
            verify(keys.reversed().first { $0.bounds.contains(point) && ($0.clip?.contains(point) ?? true) }?.control == stroke.control,
                   "The narrow layout routes the tap to the stroke button")
            filter = filter.afterControl(stroke.control, syllables: complete.syllableCount)
        }
        let selected = strokeKeys(complete, filter: filter, settings: rightHanded)
        verify(!selected.contains { $0.control.hasPrefix("stroke:") } && selected.contains { $0.control == "stroke_clear" },
               "Only the completed selection folds the picker")
        verify(selections(selected).contains { $0.0 == raw.offset && $0.1 == raw.element }, "Filtering preserves the original engine index")
        let wrongStroke = strokes[0] == 1 ? 2 : 1
        let rejected = strokeKeys(complete, filter: StrokeFilter().afterControl("stroke:\(wrongStroke)", syllables: length),
                                  height: 6_000, settings: rightHanded)
        verify(!selections(rejected).contains { $0.0 == raw.offset }, "A known mismatch removes the full-span candidate")
        verify(bridge.selectCandidateDeferred(raw.offset) && bridge.snapshot()?.committedText == raw.element.text
               && bridge.snapshot()?.composition.digits.isEmpty == true, "Selecting the full-span candidate consumes exactly the buffer")
        for ch in "81" { verify(bridge.inputKeyDeferred(ch), "Start the next word") }
        guard let nextComposition = bridge.snapshot()?.composition else { verify(false, "Missing next composition"); return }
        verify(strokeKeys(nextComposition, settings: rightHanded).contains { $0.label.contains("第1字") },
               "The next composition starts at its first character")
    }
    verify(bridge.clear() && bridge.setContext(nil), "Clear the long stroke probe")
    for ch in "8146814681468146" { verify(bridge.inputKeyDeferred(ch), "Enter the eight-slot composition") }
    guard let long = bridge.snapshot()?.composition,
          let segment = long.candidates.enumerated().first(where: { $0.element.text == "中国" && $0.element.consumedSyllables == 2 }) else {
        verify(false, "Missing segmented entry for the long composition"); return
    }
    let longFilter = StrokeFilter().afterControl("stroke:3", syllables: long.syllableCount)
    verify(selections(strokeKeys(long, filter: longFilter, height: 6_000)).contains { $0.0 == segment.offset && $0.1 == segment.element },
           "Filtering keeps two-slot segmented selection")
    verify(bridge.selectCandidate(segment.offset) && bridge.snapshot()?.committedText == "中国", "Segment commits its own text")
    guard let remaining = bridge.snapshot()?.composition else { verify(false, "Missing remaining composition"); return }
    verify(remaining.syllableCount == 6 && remaining.digits.elementsEqual(long.digits.dropFirst(4)),
           "Selecting a two-slot segment leaves six slots")
    verify(!remaining.preservesStrokeFilter(from: long) && strokeKeys(remaining).contains { $0.label.contains("第1字") },
           "Segmented selection resets the picker on the remaining digits")
    verify(bridge.clear() && bridge.setContext(nil), "Clear the segmented stroke probe")
    print("  ✓ Stroke picker at 5, 6, 7 and 32 slots, hit geometry, original index, segmented entry, unknown strokes and variants")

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

    print("[2/5] Verifying Cross-Platform Assets (.migala-userdict.tsv SHA-256, Legacy Scheme, SafeZipExtractor)...")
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

    // SafeZipExtractor deflate + path guard test
    let zipSrc = tmp2.appendingPathComponent("zipsrc")
    try FileManager.default.createDirectory(at: zipSrc, withIntermediateDirectories: true)
    try Data("a 1\n".utf8).write(to: zipSrc.appendingPathComponent("tokens.txt"))
    try Data(repeating: 0x33, count: 256).write(to: zipSrc.appendingPathComponent("silero_vad.onnx"))
    try Data(repeating: 0x55, count: 512).write(to: zipSrc.appendingPathComponent("model.int8.onnx"))
    let zipOut = tmp2.appendingPathComponent("sensevoice.zip")
    let zipProc = Process()
    zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zipProc.currentDirectoryURL = zipSrc
    zipProc.arguments = ["-q", "-9", zipOut.path, "tokens.txt", "silero_vad.onnx", "model.int8.onnx"]
    try zipProc.run()
    zipProc.waitUntilExit()
    verify(zipProc.terminationStatus == 0, "Created deflated SenseVoice fixture ZIP")

    let voiceStore = VoiceModelStore(root: container2.voiceModelsRoot)
    let importedModel = try voiceStore.importArchive(at: zipOut)
    verify(importedModel.family == "SenseVoice" && voiceStore.active()?.id == importedModel.id, "Imported & activated SenseVoice ZIP")

    print("[3/5] Verifying InputSessionCoordinator, Dynamic Return Key, One-Handed & Password Privacy...")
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
    waitUntil { latestState.composition.active && !latestState.composition.candidates.isEmpty }
    verify(latestState.composition.active, "Composition active for 8146")
    let staleCandidate = Candidate(text: "中国", pinyin: "zhong huo", kind: .word, consumedSyllables: 2)
    coord.accept(.select(index: 0, candidate: staleCandidate))
    // Selecting the pinyin focus next gives the serial worker a visible completion marker.
    coord.accept(.focusSlot(1))
    waitUntil { !latestState.composition.active || latestState.composition.focusSlot == 1 }
    verify(latestState.composition.focusSlot == 1 && editor.before.isEmpty,
           "A stale candidate tap cannot commit the same text with a different native reading or consume the buffer")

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

    let longCandidate = Candidate(text: String(repeating: "完整候选文字", count: 12), pinyin: "shi", kind: .word, consumedSyllables: 1)
    let denseCandidates = [longCandidate] + (1...319).map {
        Candidate(text: "字\($0)", pinyin: "shi", kind: .character, consumedSyllables: 1)
    }
    let denseState = KeyboardUiState(composition: Composition(preedit: "shi", candidates: denseCandidates))
    let denseLayout = KeyboardLayoutEngine(expandedCandidateHeight: { label, _, width in
        ceil(CGFloat(label.count * 18) / max(1, width - 12)) * 22 + 12
    })
    let measure: (String) -> CGFloat = { CGFloat($0.count * 18 + 24) }
    let compactKeys = denseLayout.build(panel: MigalaPanels.fullPinyin, width: 280, height: 240,
        state: denseState, candidateWidth: measure)
    let expandedKeys = denseLayout.build(panel: MigalaPanels.fullPinyin, width: 280, height: 240,
        state: denseState, expanded: true, candidateWidth: measure)
    let longKey = expandedKeys.first { $0.gesture == .gridScroll && $0.action == .select(index: 0, candidate: longCandidate) }
    verify(longKey?.bounds.width == 280 && (longKey?.bounds.height ?? 0) > 42, "Long candidate gets full width and a taller row on a small keyboard")
    verify(compactKeys.filter { $0.gesture == .stripScroll } == expandedKeys.filter { $0.gesture == .stripScroll }, "Expansion preserves the compact candidate strip")
    let endKeys = denseLayout.build(panel: MigalaPanels.fullPinyin, width: 280, height: 240,
        state: denseState, expanded: true, gridOffset: denseLayout.gridLimit, candidateWidth: measure)
    verify(endKeys.contains { $0.action == .select(index: 319, candidate: denseCandidates[319]) }, "Scrolling reaches the last untruncated candidate at its original index")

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
    verify(predKeys.contains { $0.control == "mode_icon" }, "Prediction bar exposes mode menu")
    let firstPred = predKeys.first(where: { if case .selectPrediction = $0.action { return true }; return false })
    verify(firstPred?.bounds.minX == 42 && firstPred?.bounds.height == 50, "Predictions start after the menu (42pt) with full 50pt height")

    let prefsDomain = "org.zacard.migalaime.verify.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: prefsDomain)!
    defer { defaults.removePersistentDomain(forName: prefsDomain) }
    let prefs = ImePreferences(defaults: defaults, notifyDarwin: false)
    defaults.set(false, forKey: "neuralRerankEnabled")
    verify(prefs.settings().nextWordPredictionEnabled, "Old preferences default next-word prediction on")
    prefs.update { $0.nextWordPredictionEnabled = false }
    verify(!prefs.settings().nextWordPredictionEnabled && !prefs.settings().neuralRerankEnabled, "Switches persist independently")
    let stalePrediction = latestState.predictions[0]
    coord.applySettings(prefs.settings())
    verify(latestState.predictions.isEmpty, "Turning off next-word prediction immediately clears the strip")
    coord.accept(.selectPrediction(stalePrediction))
    verify(editor.before == "中国", "Cleared prediction cannot commit through a stale tap")
    coord.commitDictation("今天去医院")
    verify(editor.before == "中国今天去医院" && latestState.predictions.isEmpty, "Direct commits still work while next-word prediction is disabled")
    coord.applySettings(KeyboardSettings(chineseMode: .qwertyQuanpin, neuralRerankEnabled: false, nextWordPredictionEnabled: false))
    for letter in "shi" { coord.accept(.pinyin(letter)) }
    waitUntil { latestState.composition.preedit == "shi" && latestState.composition.candidates.count > 100 }
    let realCandidates = latestState.composition.candidates
    verify(realCandidates.count > 100, "Full pinyin still returns deep candidates with next-word prediction disabled")
    let endOfRealGrid = denseLayout.build(panel: latestPanel, width: 280, height: 240,
        state: latestState, expanded: true, gridOffset: .greatestFiniteMagnitude, candidateWidth: measure)
    let lastIndex = realCandidates.count - 1
    let lastSelection = KeyboardAction.select(index: lastIndex, candidate: realCandidates[lastIndex], version: latestState.inputVersion)
    verify(endOfRealGrid.contains { $0.action == lastSelection }, "Full pinyin grid exposes the actual decoder tail")
    let beforeLastSelection = editor.before
    coord.accept(lastSelection)
    waitUntil { !latestState.composition.active }
    verify(editor.before == beforeLastSelection + realCandidates[lastIndex].text, "Selecting the last candidate commits the exact original text")
    verify(latestState.predictions.isEmpty, "Chinese selection keeps predictions cleared while disabled")

    defaults.removeObject(forKey: "chineseMode")
    defaults.set(true, forKey: "fullPinyin")
    defaults.set(false, forKey: "showKeyHints")
    verify(prefs.settings().chineseMode == .qwertyQuanpin, "Legacy full pinyin setting")
    prefs.setChineseMode(prefs.lastShuangpin)
    verify(prefs.settings().chineseMode == .xiaohe && prefs.settings().shuangpinHints, "Default 26-key double pinyin")
    let samples: [(MigalaInputMode, String)] = [
        (.xiaohe, "mktm"), (.ziranma, "mytm"), (.microsoft, "m;tm"),
        (.sogou, "m;tm"), (.smartABC, "mytw"), (.jiajia, "mqtj"),
    ]
    func visibleKeys() -> [LayoutKey] {
        layout.build(panel: latestPanel, width: 320, height: 212, state: latestState, candidateWidth: measure)
    }
    func tapKey(_ action: KeyboardAction) {
        guard let key = visibleKeys().first(where: { $0.action == action }) else {
            verify(false, "Missing action \(action)")
            return
        }
        verify(key.bounds.width > 25 && key.bounds.maxX <= 320.01, "Narrow one-handed geometry")
        coord.accept(key.action!)
    }
    func typeCode(_ code: String) {
        for key in code {
            let expected = latestState.composition.preedit + String(key)
            tapKey(.pinyin(key))
            waitUntil { latestState.composition.preedit == expected }
            verify(latestState.composition.preedit == expected, "Native code \(expected)")
        }
    }
    for (mode, code) in samples {
        editor.before = ""
        prefs.update { $0.chineseMode = mode; $0.oneHanded = .right; $0.shuangpinHints = true }
        let restored = ImePreferences(defaults: defaults, notifyDarwin: false).settings()
        verify(restored.chineseMode == mode, "Persisted scheme")
        coord.applySettings(restored)
        verify(visibleKeys().contains { $0.action == .pinyin(";") } == code.contains(";"), "Semicolon availability")
        typeCode("m")
        verify(PreeditFormatter.buildDisplay(for: latestState).pendingInitialLabel == "m", "Pending initial")
        verify(visibleKeys().contains { $0.action == .pinyin(Array(code)[1]) && !$0.accent && $0.activeFinals == ["ing"] }, "Legal final")
        verify(visibleKeys().contains { $0.label == "清空" && $0.action == .utility(.clear, latestState.inputVersion, mode) }, "Pending clear")
        prefs.update { $0.shuangpinHints = false }
        coord.applySettings(prefs.settings())
        verify(!visibleKeys().contains { $0.control == "sp_letter" }, "Hints disabled")
        typeCode(String(code.dropFirst()))
        tapKey(.backspace)
        waitUntil { latestState.composition.preedit == String(code.dropLast()) }
        typeCode(String(code.suffix(1)))
        verify(editor.before.isEmpty, "No literal key inserted")
        guard let index = latestState.composition.candidates.firstIndex(where: { $0.text == "明天" }) else {
            verify(false, "Missing 明天 for \(code)")
            return
        }
        tapKey(.select(index: index, candidate: latestState.composition.candidates[index], version: latestState.inputVersion))
        waitUntil { editor.before == "明天" && !latestState.composition.active }
        verify(editor.before == "明天", "Layout to editor \(mode)")
    }
    let groupedSamples: [(MigalaInputMode, String)] = [
        (.fourteenQuanpin, "BUGAO"), (.fourteenXiaohe, "BUGC"), (.fourteenZiranma, "BUGJ"),
        (.fourteenMicrosoft, "MLTM"), (.fourteenSogou, "MLTM"), (.fourteenSmartABC, "MTTQ"), (.fourteenJiajia, "MQTJ"),
    ]
    func activeFinals(_ initial: String, _ key: String) -> Set<String> {
        let state = KeyboardUiState(composition: Composition(preedit: initial), settings: KeyboardSettings(chineseMode: .fourteenXiaohe, oneHanded: .right))
        let keys = layout.build(panel: MigalaPanels.fullPinyin, width: 320, height: 212, state: state, candidateWidth: measure)
        verify(keys.filter { $0.control == "group_letter" }.allSatisfy { !$0.accent }, "Neutral key surfaces")
        return keys.first { $0.label == key }!.activeFinals
    }
    verify(activeFinals("B", "AS") == ["ong"] && activeFinals("b", "AS").isEmpty, "Grouped vs exact onset")
    verify(activeFinals("b", "JK") == ["an", "ing"] && activeFinals("a", "UI") == ["ai"], "Final subsets and zero onset")
    for width: CGFloat in [280, 320, 390, 430] {
        for side in [OneHandedMode.left, .right, .off] {
            let area = CGRect(x: side == .right ? width * 0.18 : 0, y: 0, width: side == .off ? width : width * 0.82, height: 212)
            let anchor = CGRect(x: area.minX + 5, y: 3, width: 36, height: 44)
            let menu = layout.modeMenu(anchor: anchor, area: area, mode: .fourteenXiaohe)
            verify(menu.count == 16 && menu.filter { $0.accent }.count == 1, "Menu selection")
            verify(menu.allSatisfy { area.insetBy(dx: -0.01, dy: 0).contains($0.bounds) }, "Menu width")
            for mode in MigalaInputMode.allCases {
                verify(menu.contains { $0.action == .setMode(mode) }, "Direct mode")
                let state = KeyboardUiState(settings: KeyboardSettings(chineseMode: mode, oneHanded: side))
                let keys = layout.build(panel: mode.panelId, width: width, height: 212, state: state, candidateWidth: measure)
                verify(!keys.contains { $0.label == "助记" }, "Settings-only mnemonic toggle")
                if mode.isLetterShuangpin || mode.isFourteen {
                    verify(keys.contains { $0.action == .utility(.comma, 0, mode) && $0.secondaryAction == .utility(.period, 0, mode) }, "Quick comma/period")
                }
                let options = keys.flatMap { layout.holdChoices(for: $0, area: area) }
                verify(options.allSatisfy { area.insetBy(dx: -0.01, dy: 0).contains($0.bounds) }, "Hold targets fit")
                let values = Set(options.map { $0.label })
                verify("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".allSatisfy { values.contains(String($0)) }, "Mixed alphabet and digits")
            }
        }
    }
    for (mode, code) in groupedSamples {
        editor.before = ""
        prefs.update { $0.chineseMode = mode; $0.shuangpinHints = true }
        let restored = ImePreferences(defaults: defaults, notifyDarwin: false).settings()
        verify(restored.chineseMode == mode, "14-key preference reload")
        coord.applySettings(restored)
        let groups = visibleKeys().filter { mode.groups.contains($0.label) }
        verify(groups.count == 14 && groups.allSatisfy { $0.bounds.width >= 30 }, "14 keys in narrow one-handed layout")
        verify(groups.allSatisfy { $0.control == "group_letter" && !$0.hint.contains("\n") }, "Single-row group hints")
        verify(groups.allSatisfy { !$0.hint.contains("/") && !$0.hint.contains("零") && $0.hint.split(separator: " ").allSatisfy { $0.count > 1 } }, "Compact 14-key labels")
        if mode.isShuangpin14 { verify(groups.contains { $0.cornerHint == "零" }, "Zero initial corner") }
        verify(mode.preciseLetter(on: "BN", dx: 23, dy: 1) == "n" && mode.preciseLetter(on: "UI", dx: -24, dy: 1) == "u", "Directional precision")
        verify(mode.preciseLetter(on: "BN", dx: 12, dy: 0) == nil, "Tap jitter")
        if code == "MLTM" { verify(mode.preciseLetter(on: "L;", dx: 20, dy: 0) == ";", "Semicolon gesture") }
        typeCode(String(code.prefix(1)))
        if mode.isShuangpin14 {
            verify(visibleKeys().contains { $0.action == .pinyin(Array(code)[1]) && !$0.accent && $0.activeFinals.isSubset(of: Set($0.hint.split(separator: " ").map(String.init))) }, "Only visible finals highlighted")
            verify(visibleKeys().contains { $0.label == "清空" && $0.action == .utility(.clear, latestState.inputVersion, mode) }, "Pending clear")
            prefs.update { $0.shuangpinHints = false }
            coord.applySettings(prefs.settings())
            verify(!visibleKeys().contains { $0.control == "group_letter" && (!$0.hint.isEmpty || $0.accent) }, "14-key mnemonic disabled")
        }
        typeCode(String(code.dropFirst()))
        tapKey(.backspace)
        waitUntil { latestState.composition.preedit == String(code.dropLast()) }
        typeCode(String(code.suffix(1)))
        if mode == .fourteenXiaohe {
            guard let choice = latestState.composition.pinyinChoices.first(where: { $0.spelling == "ni" }) else { verify(false, "Missing ni"); return }
            verify(visibleKeys().contains { $0.control == "readings" }, "Reading toggle")
            let readings = layout.build(panel: latestPanel, width: 320, height: 212, state: latestState,
                                        expanded: true, strokeFilter: StrokeFilter(), candidateWidth: measure)
            verify(readings.contains { $0.action == .lock(choice) }, "Expanded readings")
            coord.accept(.lock(choice))
            waitUntil { latestState.composition.locks[0] == "ni" }
            let grid = layout.build(panel: latestPanel, width: 320, height: 212, state: latestState,
                                    expanded: true, strokeFilter: StrokeFilter(), candidateWidth: measure)
            verify(grid.filter { $0.control.hasPrefix("stroke:") }.count == 5, "14-key stroke filters")
        }
        let word = code.hasPrefix("B") ? "你好" : "明天"
        guard let index = latestState.composition.candidates.firstIndex(where: { $0.text == word }) else {
            verify(false, "Missing \(word) for \(mode)"); return
        }
        tapKey(.select(index: index, candidate: latestState.composition.candidates[index], version: latestState.inputVersion))
        waitUntil { editor.before == word && !latestState.composition.active }
        verify(editor.before == word, "14-key layout to editor \(mode)")
    }
    prefs.update { $0.chineseMode = .microsoft; $0.shuangpinHints = false }
    prefs.setChineseMode(.qwertyQuanpin)
    prefs.setChineseMode(prefs.lastShuangpin)
    let restored = ImePreferences(defaults: defaults, notifyDarwin: false).settings()
    verify(restored.chineseMode == .microsoft && !restored.shuangpinHints, "Direct selection remembers profile and opt-out")
    coord.applySettings(restored)
    editor.before = ""
    typeCode("vsgo")
    for expected in ["中", "中国"] {
        let word = String(expected.suffix(1))
        guard let index = latestState.composition.candidates.firstIndex(where: { $0.text == word }) else {
            verify(false, "Missing segment \(word)")
            return
        }
        coord.accept(.select(index: index, candidate: latestState.composition.candidates[index]))
        let remaining = word == "中" ? "go" : ""
        waitUntil { editor.before == expected && latestState.composition.preedit == remaining }
        verify(editor.before == expected && latestState.composition.preedit == remaining, "Segmented commit")
    }
    typeCode("m")
    coord.applySettings(KeyboardSettings(chineseMode: .qwertyQuanpin))
    verify(!latestState.composition.active && !visibleKeys().contains { $0.action == .pinyin(";") }, "Mode switch resets")
    let noLearn = VerifyMockEditor(route: EditorRoute(allowLearning: false))
    coord.start(editor: noLearn)
    coord.applySettings(KeyboardSettings(chineseMode: .microsoft))
    let backup = MigalaCoreBridge.backupUserDict(path: container2.userDictURL.path)
    verify(backup != nil, "Readable dictionary before no-learning input")
    typeCode("m;")
    let single = latestState.composition.candidates.first?.text
    tapKey(.enter)
    waitUntil { !latestState.composition.active }
    verify(single?.count == 1 && noLearn.before == single && latestState.predictions.isEmpty, "No-learning single-character commit")
    verify(backup == MigalaCoreBridge.backupUserDict(path: container2.userDictURL.path), "No-learning editor leaves dictionary untouched")
    coord.start(editor: editor)
    coord.applySettings(KeyboardSettings(chineseMode: .qwertyQuanpin, neuralRerankEnabled: false, nextWordPredictionEnabled: false))
    print("  ✓ QWERTY 6 profiles: narrow layout, native codes, persistence, hints, semicolon and segmented editor commits")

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

    editor.before = ""
    coord.accept(.text("。"))
    coord.commitDictation("温度是 3.5，明天再聊。")
    verify(editor.before == "。温度是 3.5，明天再聊", "Dictation removes its final period and preserves typed and internal punctuation")
    verify(InputSessionCoordinator.dictationTextForCommit("好的？") == "好的？", "Dictation preserves question marks")
    verify(InputSessionCoordinator.dictationTextForCommit("Ask Dr.") == "Ask Dr.", "Dictation preserves periods in common abbreviations")
    verify(InputSessionCoordinator.dictationTextForCommit("Wait...") == "Wait...", "Dictation preserves ellipses")

    var voiceState = latestState
    voiceState.voiceStatus = "正在录音…"
    voiceState.voiceRecording = true
    coord.applySettings(KeyboardSettings(neuralRerankEnabled: false))
    coord.accept(.switchPanel(MigalaPanels.chinese))
    coord.commitDictation("今天去医院")
    waitUntil { !latestState.predictions.isEmpty }
    verify(!latestState.predictions.isEmpty, "Re-enabling restores predictions on a subsequent commit")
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

    print("[4/5] Verifying Jump-Free Speech Recognition (Standby Privacy Gate + Short-Tap VAD + Spacebar PTT)...")
    let tmp4 = FileManager.default.temporaryDirectory.appendingPathComponent("migala-v4-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp4) }
    let container4 = AppGroupContainer(customRootURL: tmp4)
    let suite4 = "verify.migala.\(UUID().uuidString)"
    let defaults4 = UserDefaults(suiteName: suite4)!
    defer { defaults4.removePersistentDomain(forName: suite4) }
    let prefs4 = ImePreferences(defaults: defaults4, notifyDarwin: false)
    verify(prefs4.settings().voiceStandbyPolicy == .onDemandOnly, "Default iOS voice policy is onDemandOnly")
    prefs4.update { $0.voiceStandbyPolicy = .smart3Min } // Explicitly enable warm standby to verify optional SenseVoice daemon IPC
    let vStore4 = VoiceModelStore(root: container4.voiceModelsRoot)

    let synthCapture = SyntheticCapture()
    let scriptedAsr = ScriptedOfflineAsr()
    let daemon = JumpFreeVoiceDaemon(
        container: container4,
        preferences: prefs4,
        voiceStore: vStore4,
        captureFactory: { synthCapture },
        customEngineFactory: { (scriptedAsr, nil) }
    )

    let standbySema = DispatchSemaphore(value: 0)
    daemon.activateStandby { _ in standbySema.signal() }
    _ = standbySema.wait(timeout: .now() + 2.0)
    verify(daemon.ipc.isDaemonWarm() && daemon.ipc.readState().phase == .standby, "Daemon entered warm standby")

    // Privacy gate check in standby
    synthCapture.pushFrames(count: 35, amplitude: 9000)
    Thread.sleep(forTimeInterval: 0.06)
    verify(scriptedAsr.receivedFrames == 0, "Standby privacy gate dropped 100% of idle frames")

    var dictatedCommits: [String] = []
    var voiceUi = KeyboardVoiceClient.UiSnapshot.hidden
    var jumpedURL: URL?

    let voiceClient = KeyboardVoiceClient(
        ipc: VoiceIpcBus(container: container4),
        hasFullAccess: { true },
        postToMain: { $0() },
        onUiUpdate: { voiceUi = $0 },
        onCommitSegment: { text, _ in
            dictatedCommits.append(InputSessionCoordinator.dictationTextForCommit(text))
        },
        onOpenBootstrapURL: { jumpedURL = $0 }
    )

    // Short-tap continuous VAD dictation -> 0 jump!
    voiceClient.handle(.voiceDown)
    voiceClient.handle(.voice)
    Thread.sleep(forTimeInterval: 0.08)
    verify(jumpedURL == nil && voiceUi.recording, "Zero-jump short-tap dictation active")

    synthCapture.pushFrames(count: 8, amplitude: 7200)
    Thread.sleep(forTimeInterval: 0.15)
    voiceClient.drainSegments()
    verify(dictatedCommits == ["今天天气真不错", "我们下午三点开会"], "Received VAD segments over App Group IPC without terminal periods")

    voiceClient.handle(.voice) // Finish dictation -> back to standby
    Thread.sleep(forTimeInterval: 0.12)
    voiceClient.syncFromDaemonState()
    verify(daemon.ipc.readState().phase == .standby && voiceUi.status.isEmpty, "Returned cleanly to warm standby")

    // Spacebar Push-to-Talk -> 0 jump!
    dictatedCommits.removeAll()
    voiceClient.handle(.voiceDown)
    voiceClient.handle(.voiceHold)
    Thread.sleep(forTimeInterval: 0.08)
    verify(voiceUi.status == "松开立即上屏", "Spacebar Push-to-Talk holding UI active")
    synthCapture.pushFrames(count: 5, amplitude: 5600)
    Thread.sleep(forTimeInterval: 0.08)
    voiceClient.handle(.voiceRelease)
    Thread.sleep(forTimeInterval: 0.15)
    voiceClient.drainSegments()
    voiceClient.syncFromDaemonState()
    verify(dictatedCommits == ["好的收到马上处理"] && jumpedURL == nil, "Spacebar Push-to-Talk committed immediately on release with zero jump")

    daemon.shutdownSync()

    print("[5/5] Verifying DictationSegments Continuation Speech Filter...")
    verify(!DictationSegments.hasContinuationSpeech([Float](repeating: 0, count: 640)), "Rejects digital silence")
    let hum = (0..<640).map { i in 0.05 * Float(sin(2.0 * .pi * 25.0 * Double(i) / 16000.0)) }
    verify(!DictationSegments.hasContinuationSpeech(hum), "Rejects low-frequency hum")
    let voiced = (0..<640).map { i -> Float in
        let t = Double(i) / 16000.0
        return Float(0.08 * sin(2.0 * .pi * 220.0 * t) + 0.05 * sin(2.0 * .pi * 550.0 * t))
    }
    verify(DictationSegments.hasContinuationSpeech(voiced), "Accepts voiced speech harmonic")

    print("ALL 5 IOS CORE & JUMP-FREE VOICE VERIFICATION SUITES PASSED!")
}

verifyCoordinatorOrdering()
try runAllChecks()
