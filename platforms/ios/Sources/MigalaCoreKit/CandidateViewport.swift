import Foundation

public struct CandidateViewport: Equatable {
    public private(set) var expanded = false
    public private(set) var sideOffset: CGFloat = 0
    public private(set) var stripOffset: CGFloat = 0
    public private(set) var gridOffset: CGFloat = 0

    public init() {}

    public mutating func update(from oldState: KeyboardUiState, panel previousPanel: String,
                                to state: KeyboardUiState, panel: String) {
        let previous = oldState.composition
        let next = state.composition
        // A partial selection consumes a prefix without starting a new input.
        // The coordinator identifies it explicitly, even for repeated syllables.
        let partial = state.partialSelectionId != oldState.partialSelectionId && next.active
        let codeChanged = previous.preedit != next.preedit || previous.digits != next.digits
        let appendedT9Digit = [MigalaInputMode.t9Shuangpin, .t9Quanpin].contains(oldState.settings.chineseMode) &&
            [MigalaInputMode.t9Shuangpin, .t9Quanpin].contains(state.settings.chineseMode) &&
            next.digits.count > previous.digits.count &&
            next.digits.starts(with: previous.digits)
        if state.sessionId != oldState.sessionId || previousPanel != panel ||
            oldState.settings.chineseMode != state.settings.chineseMode ||
            oldState.voiceStatus.isEmpty != state.voiceStatus.isEmpty ||
            (codeChanged && !partial && !appendedT9Digit) ||
            (!next.active && oldState.predictions != state.predictions) {
            self = CandidateViewport()
            return
        }
        if appendedT9Digit {
            stripOffset = 0
            gridOffset = 0
        }
        if previous.pinyinChoices != next.pinyinChoices { sideOffset = 0 }
        if next.candidates.isEmpty && !(state.settings.chineseMode.isFourteen && next.active) {
            expanded = false
        }
    }

    public mutating func toggle() {
        expanded.toggle()
    }

    public mutating func willSend(_ action: KeyboardAction, mode: MigalaInputMode) {
        if action == .clear && mode.isFourteen { self = CandidateViewport() }
    }

    // A partial selection can shrink the result set. Start the next drag at the
    // last visible row, not at an unreachable offset from the longer list.
    public mutating func constrain(to layout: KeyboardLayoutEngine) {
        stripOffset = min(stripOffset, layout.stripLimit)
        if expanded { gridOffset = min(gridOffset, layout.gridLimit) }
        if layout.sideLimit > 0 { sideOffset = min(sideOffset, layout.sideLimit) }
    }

    public mutating func scroll(_ gesture: KeyGestureKind, by delta: CGFloat, in layout: KeyboardLayoutEngine) {
        switch gesture {
        case .gridScroll: gridOffset = min(max(0, gridOffset - delta), layout.gridLimit)
        case .stripScroll: stripOffset = min(max(0, stripOffset - delta), layout.stripLimit)
        case .sideScroll: sideOffset = min(max(0, sideOffset - delta), layout.sideLimit)
        default: break
        }
    }
}

/// The first drag consumes the full travel from touch-down. After that only the
/// movement since the last sample counts, including a reversal across the origin.
public enum CandidateDrag: Equatable {
    case tap(inside: Bool)
    case scroll(delta: CGFloat)

    public static func resolve(key: LayoutKey, start: CGPoint, previous: CGPoint,
                               current: CGPoint, dragging: Bool) -> CandidateDrag {
        if key.gesture == .stripScroll {
            if dragging || abs(current.x - start.x) > 12 {
                return .scroll(delta: current.x - previous.x)
            }
            return .tap(inside: current.y >= -18 && current.y <= key.bounds.maxY + 22)
        }
        if dragging || abs(current.y - start.y) > 12 {
            return .scroll(delta: current.y - previous.y)
        }
        return .tap(inside: current.x >= key.bounds.minX - 24 && current.x <= key.bounds.maxX + 24)
    }
}
