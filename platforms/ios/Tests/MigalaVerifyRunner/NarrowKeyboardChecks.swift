import Foundation
import MigalaCoreKit

private let widths: [CGFloat] = [320, 375, 393, 430]
private let modes: [MigalaInputMode] = [.t9Shuangpin, .fourteenXiaohe, .xiaohe, .qwertyQuanpin]

private func isCode(_ key: LayoutKey) -> Bool {
    switch key.action {
    case .digit: return true
    case .pinyin(let letter): return letter != "'"
    default: return false
    }
}

private func keyboardFixture(_ mode: MigalaInputMode, _ side: OneHandedMode) -> KeyboardUiState {
    let choices = ["ni", "li", "di", "mi", "yi", "shi"].map { PinyinChoice(slot: 0, spelling: $0) }
    let candidates = (0..<80).map { Candidate(text: "字\($0)", pinyin: "zi", kind: .word, consumedSyllables: 1) }
    return KeyboardUiState(composition: Composition(preedit: "nihc", digits: mode == .t9Shuangpin ? [6, 4, 4, 7] : [],
                                                      candidates: candidates, pinyinChoices: choices),
                           settings: KeyboardSettings(chineseMode: mode, oneHanded: side))
}

private func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
    let x = max(0, rect.minX - point.x, point.x - rect.maxX)
    let y = max(0, rect.minY - point.y, point.y - rect.maxY)
    return x * x + y * y
}

func verifyNarrowKeys() {
    var total = 0
    var misses = 0
    var tooSmall = 0
    for mode in modes {
        for width in widths {
            for side in OneHandedMode.allCases {
                let layout = KeyboardLayoutEngine()
                let state = keyboardFixture(mode, side)
                if side == .off {
                    let idle = KeyboardUiState(settings: state.settings, needsInputModeSwitchKey: true)
                    let toolbar = layout.build(panel: mode.panelId, width: width, height: 266,
                                               state: idle, candidateWidth: { _ in 56 }).filter { $0.bounds.maxY <= 50 }
                    verify(toolbar.count == 7 && toolbar.allSatisfy { $0.bounds.width >= 44 && $0.bounds.height >= 44 },
                           "toolbar targets with globe \(width) \(mode)")
                    let grid = layout.build(panel: mode.panelId, width: width, height: 266, state: state,
                                            expanded: true, candidateWidth: { _ in 56 })
                    verify(grid.filter { $0.gesture == .gridScroll }.allSatisfy { $0.bounds.height >= 44 }, "grid targets")
                }
                let keys = layout.build(panel: mode.panelId, width: width, height: 266, state: state, candidateWidth: { _ in 56 })
                for key in keys where key.control == "mode_icon" || key.control == "expand" || key.gesture == .stripScroll {
                    let visual = layout.visualBounds(for: key, panel: mode.panelId, state: state)
                    verify(visual.minY == 14 && visual.maxY == 50 && key.bounds.height == 50, "preedit visual band")
                }
                let code = keys.filter(isCode)
                let keycaps = code.map { $0.bounds.insetBy(dx: 2.6, dy: 3.2) }
                let body = keys.filter { $0.bounds.minY >= 50 }
                let area = layout.activeArea(size: CGSize(width: width, height: 266), side: side)
                let first = keys.first { $0.gesture == .stripScroll }!
                verify(first.bounds.minX == area.minX && first.clip?.minX == area.minX, "strip begins at active edge")
                verify(abs(first.clip!.width - (area.width - 88)) < 0.01, "strip reserves only mode and arrow")
                let arrow = keys.first { $0.control == "expand" }!
                verify(arrow.bounds.width == 44 && arrow.bounds.height == 50 && abs(arrow.bounds.maxX - area.maxX) < 0.01,
                       "full-height arrow at right edge")
                if side == .off {
                    if mode == .t9Shuangpin && body.contains(where: { $0.gesture == .sideScroll && $0.bounds.height < 44 }) {
                        tooSmall += 1
                    }
                    let symbol = body.first { $0.label == "符" }!
                    let mid = symbol.bounds.midX
                    for x in [mid - 21.99, mid + 21.99] {
                        let point = CGPoint(x: x, y: symbol.bounds.midY)
                        if KeyboardLayoutEngine.hitTest(point, in: keys) != symbol { tooSmall += 1 }
                    }
                }
                if mode.isFourteen {
                    for expanded in [true, false] {
                        let visible = layout.build(panel: mode.panelId, width: width, height: 266, state: state,
                                                   expanded: expanded, stripOffset: 138, candidateWidth: { _ in 60 })
                        let stripWidth = first.clip!.width - (expanded ? 48 : 0)
                        verify(abs(layout.stripLimit - (80 * 60 - stripWidth)) < 0.01, "full strip scroll range")
                        verify(visible.contains { $0.gesture == .sideScroll } == expanded, "reading rail only in grid")
                        for y in [CGFloat(0.5), 13.5, 32, 49.5] {
                            for dx in [CGFloat(0.5), 41, 43, 53.5] {
                                let hit = KeyboardLayoutEngine.hitTest(CGPoint(x: area.minX + dx, y: y), in: visible)
                                verify(hit?.gesture == .stripScroll && hit?.label == (dx < 42 ? "字2" : "字3"),
                                       "scrolled candidates own the full leading header")
                            }
                            let hit = KeyboardLayoutEngine.hitTest(CGPoint(x: area.maxX - 1, y: y), in: visible)
                            verify(hit?.control == "expand" && hit?.label == (expanded ? "∧" : "∨"), "arrow toggles grid")
                        }
                    }
                }
                let gutter = keys.first { $0.control == "one_handed_expand" }
                let start = side == .right ? width * 0.18 : 0
                let end = side == .left ? width * 0.82 : width
                for y in stride(from: CGFloat(0.5), to: 266, by: 4) {
                    for x in stride(from: CGFloat(0.5), to: width, by: 4) {
                        let p = CGPoint(x: x, y: y)
                        total += 1
                        let hit = KeyboardLayoutEngine.hitTest(p, in: keys)
                        if x < start || x >= end {
                            verify(hit == (y < 50 ? nil : gutter), "single-hand gutter \(p)")
                            continue
                        }
                        if y < 50 {
                            if let hit { verify(hit.bounds.contains(p) && hit.clip?.contains(p) != false, "clipped header \(p)") }
                            continue
                        }
                        guard let hit else { verify(false, "dead zone \(mode) \(width) \(p)"); return }
                        if let cap = body.first(where: { $0.bounds.insetBy(dx: 2.6, dy: 3.2).contains(p) }) {
                            verify(hit == cap, "visible key changed \(mode) \(width) \(p)")
                            continue
                        }
                        if y >= 212 { continue }
                        let nearest = keycaps.map { distance(p, $0) }.min()!
                        // Staggered middle margins belong to the letter field. Preserve
                        // the outer margins of the function keys and the side rail.
                        let staggered = !mode.isFourteen && mode != .t9Shuangpin && (104..<158).contains(y)
                        let inCodeCell = code.contains { $0.bounds.contains(p) }
                        let rowGap = !mode.isFourteen && mode != .t9Shuangpin && abs(y - 158) < 3.2
                        let sideGap = code.contains { $0.bounds.insetBy(dx: -2.6, dy: -3.2).contains(p) }
                        if staggered || inCodeCell || rowGap || sideGap || nearest <= 2.6 * 2.6 {
                            if !isCode(hit) || distance(p, hit.bounds.insetBy(dx: 2.6, dy: 3.2)) > nearest + 0.0001 {
                                if misses < 4 { print("  MISS \(mode) \(width) \(p) → \(hit.label)") }
                                misses += 1
                            }
                        }
                    }
                }
                for key in body {
                    for point in [CGPoint(x: key.bounds.midX, y: key.bounds.midY),
                                  CGPoint(x: key.bounds.minX + 2.61, y: key.bounds.minY + 3.21),
                                  CGPoint(x: key.bounds.maxX - 2.61, y: key.bounds.maxY - 3.21)] {
                        verify(KeyboardLayoutEngine.hitTest(point, in: keys) == key, "keycap corners \(mode) \(width) \(point)")
                    }
                }
            }
        }
    }
    verify(misses == 0 && tooSmall == 0, "\(total) points, \(misses) wrong nearest keys, \(tooSmall) undersized or overlapping targets")
    print("  PASS \(total) sampled points + keycap corners and centers, 4 widths × 4 modes × 3 hand positions")
}

func verifyViewport() {
    verifyCandidateDrag()
    var failures: [String] = []
    var appendedDigitsViewport = CandidateViewport()
    let t9Base = keyboardFixture(.t9Shuangpin, .off)
    let t9Panel = MigalaInputMode.t9Shuangpin.panelId
    let t9Layout = KeyboardLayoutEngine()
    _ = t9Layout.build(panel: t9Panel, width: 320, height: 266, state: t9Base, expanded: true,
                       candidateWidth: { _ in 56 })
    appendedDigitsViewport.scroll(.stripScroll, by: -67, in: t9Layout)
    appendedDigitsViewport.toggle()
    appendedDigitsViewport.scroll(.gridScroll, by: -129, in: t9Layout)
    var appendedDigits = t9Base
    appendedDigits.composition = Composition(preedit: t9Base.composition.preedit,
                                              digits: t9Base.composition.digits + [2],
                                              candidates: t9Base.composition.candidates,
                                              pinyinChoices: t9Base.composition.pinyinChoices)
    appendedDigitsViewport.update(from: t9Base, panel: t9Panel, to: appendedDigits, panel: t9Panel)
    verify(appendedDigitsViewport.expanded, "appended T9 digit keeps candidate grid expanded")
    verify(appendedDigitsViewport.stripOffset == 0 && appendedDigitsViewport.gridOffset == 0,
           "appended T9 digit resets candidate offsets")
    for (name, digits) in [("delete", [6, 4, 4]), ("replace", [6, 4, 5, 7])] {
        var changed = t9Base
        changed.composition = Composition(preedit: t9Base.composition.preedit, digits: digits,
                                           candidates: t9Base.composition.candidates,
                                           pinyinChoices: t9Base.composition.pinyinChoices)
        var changedViewport = CandidateViewport()
        changedViewport.toggle()
        changedViewport.update(from: t9Base, panel: t9Panel, to: changed, panel: t9Panel)
        verify(!changedViewport.expanded, "T9 digit \(name) closes candidate grid")
    }
    for mode in modes {
        let base = keyboardFixture(mode, .off)
        let panel = mode.panelId
        var viewport = CandidateViewport()
        let layout = KeyboardLayoutEngine()
        _ = layout.build(panel: panel, width: 320, height: 266, state: base, expanded: true,
                         candidateWidth: { _ in 56 })
        viewport.scroll(.stripScroll, by: -67, in: layout)
        viewport.toggle()
        viewport.scroll(.gridScroll, by: -129, in: layout)
        viewport.toggle()
        viewport.toggle()
        if viewport.gridOffset != 129 || viewport.stripOffset != 67 { failures.append("reopen \(mode)") }
        let initial = viewport
        var reordered = base
        reordered.composition = Composition(preedit: base.composition.preedit, digits: base.composition.digits,
                                             candidates: base.composition.candidates.reversed())
        viewport.update(from: base, panel: panel, to: reordered, panel: panel)
        if viewport != initial { failures.append("rerank \(mode)") }
        var partial = base
        partial.composition = Composition(preedit: "hc", digits: Array(base.composition.digits.dropFirst(2)),
                                          candidates: Array(base.composition.candidates.dropFirst()))
        partial.partialSelectionId += 1
        viewport = initial
        viewport.willSend(.select(index: 0, candidate: base.composition.candidates[0]), mode: mode)
        verify(viewport.expanded, "keep grid while resolving selection")
        var collapsed = viewport
        collapsed.toggle()
        collapsed.update(from: base, panel: panel, to: partial, panel: panel)
        verify(!collapsed.expanded, "partial selection respects manual collapse")
        viewport.update(from: base, panel: panel, to: partial, panel: panel)
        verify(viewport.expanded, "partial selection keeps grid open")
        if viewport.gridOffset != 129 || viewport.stripOffset != 67 { failures.append("segment \(mode)") }
        var shorter = partial
        shorter.composition = Composition(preedit: "hc", candidates: Array(base.composition.candidates.prefix(18)))
        _ = layout.build(panel: panel, width: 320, height: 266, state: shorter, expanded: true,
                         gridOffset: viewport.gridOffset, candidateWidth: { _ in 56 })
        viewport.constrain(to: layout)
        verify(viewport.gridOffset == min(129, layout.gridLimit), "clamp reduced grid to final page")
        viewport.scroll(.gridScroll, by: 5, in: layout)
        verify(viewport.gridOffset == max(0, min(129, layout.gridLimit) - 5), "first drag after partial moves immediately")
        viewport = initial
        if mode.isFourteen {
            viewport.willSend(.lock(base.composition.pinyinChoices[0]), mode: mode)
            var locked = base
            locked.composition = Composition(preedit: base.composition.preedit, locks: [0: "ni"],
                                             candidates: base.composition.candidates, pinyinChoices: base.composition.pinyinChoices)
            viewport.update(from: base, panel: panel, to: locked, panel: panel)
            if !viewport.expanded || viewport.gridOffset != 129 { failures.append("reading lock") }
        }
        for event in ["append", "delete", "finish", "session", "panel", "voice", "mode"] {
            viewport = initial
            var next = base
            var nextPanel = panel
            switch event {
            case "append": next.composition = Composition(preedit: "nihcn", candidates: base.composition.candidates)
            case "delete": next.composition = Composition(preedit: "nih", candidates: base.composition.candidates)
            case "finish": next.composition = Composition()
            case "session": next.sessionId += 1
            case "panel": nextPanel = MigalaPanels.number
            case "voice": next.voiceStatus = "录音"
            default: next.settings.chineseMode = .ziranma
            }
            viewport.update(from: base, panel: panel, to: next, panel: nextPanel)
            if viewport != CandidateViewport() { failures.append("\(event) \(mode)") }
        }
    }
    verify(failures.isEmpty, failures.joined(separator: ", "))
    print("  PASS viewport collapse, rerank, segment, reading lock, code changes, commit, editor, panel, mode and voice")
}

private func verifyCandidateDrag() {
    let start = CGPoint(x: 30, y: 75)
    for gesture in [KeyGestureKind.sideScroll, .gridScroll, .stripScroll] {
        let horizontal = gesture == .stripScroll
        let key = LayoutKey(label: "字", bounds: CGRect(x: 0, y: horizontal ? 0 : 50, width: 60, height: 50), gesture: gesture)
        let origin = horizontal ? CGPoint(x: 30, y: 25) : start
        let jitter = horizontal ? CGPoint(x: 18, y: 25) : CGPoint(x: 30, y: 63)
        let outside = horizontal ? CGPoint(x: 30, y: -19) : CGPoint(x: -25, y: 75)
        let first = horizontal ? CGPoint(x: 15, y: 25) : CGPoint(x: 30, y: 60)
        let reverse = horizontal ? CGPoint(x: 19, y: 25) : CGPoint(x: 30, y: 64)
        func drag(to point: CGPoint, after last: CGPoint? = nil) -> CandidateDrag {
            CandidateDrag.resolve(key: key, start: origin, previous: last ?? origin,
                                  current: point, dragging: last != nil)
        }
        verify(drag(to: jitter) == .tap(inside: true), "candidate tap jitter \(gesture)")
        verify(drag(to: outside) == .tap(inside: false), "candidate cancelled outside \(gesture)")
        verify(drag(to: first) == .scroll(delta: -15), "candidate first drag \(gesture)")
        verify(drag(to: reverse, after: first) == .scroll(delta: 4), "candidate drag reversal \(gesture)")
        verify(drag(to: origin, after: reverse) == .scroll(delta: 11), "drag stays consumed at origin \(gesture)")
    }
    print("  PASS tap tolerance, outside cancellation and drag reversal on strip, grid and side rail")
}
