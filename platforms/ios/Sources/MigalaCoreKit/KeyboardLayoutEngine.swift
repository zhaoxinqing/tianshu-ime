import CoreGraphics
import Foundation

public enum KeyGestureKind: String, Equatable, Sendable {
    case tap
    case backspace
    case cursorAndSpaceVoice
    case sideScroll
    case stripScroll
    case gridScroll
}

public enum KeyboardShiftState: Equatable, Sendable {
    case lower
    case once
    case caps
}

public struct LayoutKey: Equatable, Sendable {
    public let label: String
    public let bounds: CGRect
    public let action: KeyboardAction?
    public let secondaryAction: KeyboardAction?
    public let hint: String
    public let activeFinals: Set<String>
    public let cornerHint: String
    public let gesture: KeyGestureKind
    public let control: String
    public let accent: Bool
    public let plain: Bool
    public let mutedText: Bool
    public let typoHighlight: Bool
    public let clip: CGRect?

    public init(
        label: String,
        bounds: CGRect,
        action: KeyboardAction? = nil,
        secondaryAction: KeyboardAction? = nil,
        hint: String = "",
        activeFinals: Set<String> = [],
        cornerHint: String = "",
        gesture: KeyGestureKind = .tap,
        control: String = "",
        accent: Bool = false,
        plain: Bool = false,
        mutedText: Bool = false,
        typoHighlight: Bool = false,
        clip: CGRect? = nil
    ) {
        self.label = label
        self.bounds = bounds
        self.action = action
        self.secondaryAction = secondaryAction
        self.hint = hint
        self.activeFinals = activeFinals
        self.cornerHint = cornerHint
        self.gesture = gesture
        self.control = control
        self.accent = accent
        self.plain = plain
        self.mutedText = mutedText
        self.typoHighlight = typoHighlight
        self.clip = clip
    }
}

public struct StrokeFilter: Equatable, Sendable {
    public private(set) var strokes: [Int] = []
    public var active: Bool { !strokes.isEmpty }

    public init() {}

    public func afterControl(_ control: String, syllables: Int) -> StrokeFilter {
        var next = self
        switch control {
        case "stroke_undo":
            if !next.strokes.isEmpty { next.strokes.removeLast() }
        case "stroke_clear", "stroke_clear_empty":
            return StrokeFilter()
        default:
            guard control.hasPrefix("stroke:"), let selected = Int(control.dropFirst("stroke:".count)),
                  (1...5).contains(selected), next.strokes.count < syllables else { return self }
            next.strokes.append(selected)
        }
        return next
    }
}

public extension Composition {
    func supportsStrokeFilter(in mode: MigalaInputMode) -> Bool {
        syllableCount > 0 && ((mode == .t9Shuangpin && digits.count >= 2 && digits.count.isMultiple(of: 2))
            || (mode.isShuangpin14 && preedit.filter { $0 != "'" }.count == syllableCount * 2))
    }

    /// A digit queued before expanding may finish decoding after the grid opens.
    /// Keep the grid and selected strokes when the existing digit pairs are still a prefix.
    func preservesStrokeFilter(from previous: Composition) -> Bool {
        guard !candidates.isEmpty, locks == previous.locks else { return false }
        return (digits == previous.digits && preedit == previous.preedit)
            || (digits.count > previous.digits.count && digits.starts(with: previous.digits))
    }
}

/// Cross-platform pure CoreGraphics layout engine matching v1.2.2 `IosMinimal` geometry:
/// - T9 Chinese (`t9_cn` — Shuangpin & Quanpin), 26-key Chinese (`qwerty_cn`), 26-key English (`qwerty_en`),
///   9-key Number (`num_pad`), 4-tab Symbols (`symbol_basic`), Edit Pad (`edit_pad`), Quick Phrases (`quick_phrases`),
///   One-Handed 82% frame transformer, iOS `needsInputModeSwitchKey` (`🌐`), and Minimal Voice Panel!
public final class KeyboardLayoutEngine {
    public static let defaultHeaderPt: CGFloat = 50
    public static let defaultBodyPt: CGFloat = 216
    public static let defaultPreeditPt: CGFloat = 14

    // Unified bottom-row horizontal zone boundaries across Chinese T9, Chinese 26-key, English 26-key, Number, and Symbol panels:
    // [ 123 (0..0.158) ] [ 符 (0.158..0.285) ] [ Space (0.285..0.680) ] [ 中/英 (0.680..0.836) ] [ Enter (0.836..1.0) ]
    private static let bottomNumRight: CGFloat = 0.158
    private static let bottomSymRight: CGFloat = 0.285
    private static let bottomSpaceRight: CGFloat = 0.680
    private static let bottomLangRight: CGFloat = 0.836

    public let pt: CGFloat
    public var headerHeight: CGFloat { Self.defaultHeaderPt * pt }
    public var preeditHeight: CGFloat { Self.defaultPreeditPt * pt }

    public private(set) var sideLimit: CGFloat = 0
    public private(set) var stripLimit: CGFloat = 0
    public private(set) var gridLimit: CGFloat = 0

    private var keys: [LayoutKey] = []
    private var hintMode: MigalaInputMode?
    private var qwertyHints: [String: [String: String]] = [:]
    private var strokeCandidates: [Candidate] = []
    private var strokeQuery: StrokeFilter?
    private var strokeSyllables = 0
    private var strokeIndices: [Int] = []
    private let expandedCandidateWidth: ((String, Bool) -> CGFloat)?
    private let expandedCandidateHeight: (String, Bool, CGFloat) -> CGFloat

    private let t9Labels = ["1", "2 abc", "3 def", "4 ghi", "5 jkl", "6 mno", "7 pqrs", "8 tuv", "9 wxyz"]
    private let t9QuanpinHints = ["分词", "", "", "", "", "", "", "", ""]
    private let shuangpinHints = [
        "ong ou ing",
        "零 iang ai",
        "üe er en",
        "ia uang ie",
        "ang an",
        "in uo iong ui",
        "ao uan",
        "un iu eng ü ei",
        "ian ua uai iao",
    ]
    private let initialsByDigit = ["", "", "零 b c", "d f ch", "g h r", "j k l", "m n", "p q s", "t zh sh", "w x y z"]
    private let cornerHints: [Int: String] = [3: "ch", 4: "r", 8: "zh sh"]
    private let cornerInitials: Set<String> = ["r", "zh", "ch", "sh"]
    private let hiddenFinals: Set<String> = ["a", "e", "i", "o", "u"]
    private let t9StandardLetters = ["", "", "abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz"]
    private let punctuation = "， 。 ？ ！ 、 ： ； … ～ “ ” @".split(separator: " ").map(String.init)
    private let fallbackFourPunct = ["，", "。", "？", "！"]
    private let mathSymbols = "+ − * / = % ¥ $ : #".split(separator: " ").map(String.init)

    private let qwertyRowSecondary: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["@", "#", "¥", "%", "&", "-", "+", "（", "）"],
        ["*", "“", "’", "：", "；", "！", "？"],
    ]
    private let enRowSecondary: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["@", "#", "$", "%", "&", "-", "+", "(", ")"],
        ["*", "\"", "'", ":", ";", "!", "?"],
    ]

    public let symbolTabs = ["中文常用", "英文半角", "成对括号", "数字序号"]
    private lazy var symbolPages: [[String]] = [
        punctuation + "（ ） 《 》 「 」 · — 【 】 〈 〉 ￥".split(separator: " ").map(String.init),
        ", . ? ! : ; ' \" / \\ - _ + = @ # $ % & * ~ ` ^ | < >".split(separator: " ").map(String.init),
        "“” ‘’ （） 《》 「」 『』 【】 〈〉 () [] {} <>".split(separator: " ").map(String.init),
        "① ② ③ ④ ⑤ ⑥ ⑦ ⑧ ⑨ ⑩ Ⅰ Ⅱ Ⅲ Ⅳ Ⅴ Ⅵ Ⅶ Ⅷ Ⅸ Ⅹ ¹ ² ³ ⁴".split(separator: " ").map(String.init),
    ]

    public init(
        pointScale: CGFloat = 1.0,
        expandedCandidateWidth: ((String, Bool) -> CGFloat)? = nil,
        expandedCandidateHeight: @escaping (String, Bool, CGFloat) -> CGFloat = { _, _, _ in 0 }
    ) {
        self.pt = pointScale
        self.expandedCandidateWidth = expandedCandidateWidth
        self.expandedCandidateHeight = expandedCandidateHeight
    }

    public func modeMenu(anchor: CGRect, area: CGRect, mode: MigalaInputMode) -> [LayoutKey] {
        var modes: [MigalaInputMode] = [.t9Quanpin, .t9Shuangpin, .fourteenQuanpin, .qwertyQuanpin]
        for item in MigalaInputMode.allCases where item.isShuangpin26 {
            if let grouped = MigalaInputMode(rawValue: item.rawValue + 10) { modes += [grouped, item] }
        }
        let width = min(area.width, 348 * pt)
        let left = max(area.minX, min(anchor.midX - width / 2, area.maxX - width))
        let row = min(50 * pt, (area.maxY - anchor.maxY) / 4)
        return modes.enumerated().map { i, item in
            let x = left + CGFloat(i % 4) * width / 4
            let y = anchor.maxY + CGFloat(i / 4) * row
            let label: String
            if item.isLetterShuangpin {
                label = (item.isFourteen ? "14键" : "26键") + "\n" + item.baseProfile.shortLabel
            } else if item == .t9Shuangpin {
                label = "九宫格\n天枢双拼"
            } else {
                label = item.displayName.replacingOccurrences(of: "全拼", with: "\n全拼")
            }
            return LayoutKey(label: label, bounds: CGRect(x: x, y: y, width: width / 4, height: row),
                             action: .setMode(item), control: "mode_choice", accent: item == mode)
        }
    }

    public func holdChoices(for key: LayoutKey, area: CGRect) -> [LayoutKey] {
        var values = ""
        switch key.action {
        case .digit(let n):
            let letters = t9StandardLetters[n]
            values = String(n) + (n == 1 ? "0" : "") + letters + letters.uppercased()
        case .pinyin(let ch) where ch.isLetter:
            let letters = key.label.lowercased().filter { $0.isLetter }
            if case .text(let original, _) = key.secondaryAction { values = original }
            values += letters + letters.uppercased()
            let top = Array("qwertyuiop")
            for letter in letters {
                if let column = top.firstIndex(of: letter) { values += qwertyRowSecondary[0][column] }
                else if let digit = t9StandardLetters.firstIndex(where: { $0.contains(letter) }) { values += String(digit) }
            }
        default: return []
        }
        var seen: Set<Character> = []
        let choices = values.filter { seen.insert($0).inserted }
        let cell = min(41 * pt, area.width / CGFloat(choices.count))
        let width = cell * CGFloat(choices.count)
        let left = max(area.minX, min(key.bounds.midX - width / 2, area.maxX - width))
        return choices.enumerated().map { index, value in
            let rect = CGRect(x: left + CGFloat(index) * cell, y: key.bounds.minY - 45 * pt, width: cell, height: 42 * pt)
            return LayoutKey(label: String(value), bounds: rect, action: .text(String(value)))
        }
    }

    public func initials(for digit: Int, state: KeyboardUiState) -> [String] {
        let raw: String
        if let hints = state.schemeHints, digit >= 0 && digit < hints.digits.count {
            raw = hints.digits[digit].initials
        } else if digit >= 0 && digit < initialsByDigit.count {
            raw = initialsByDigit[digit]
        } else {
            raw = ""
        }
        return raw.split(separator: " ").map(String.init)
    }

    public func build(
        panel: String,
        width: CGFloat,
        height: CGFloat,
        state: KeyboardUiState,
        expanded: Bool = false,
        shift: KeyboardShiftState = .lower,
        symbolTab: Int = 0,
        sideOffset: CGFloat = 0,
        stripOffset: CGFloat = 0,
        gridOffset: CGFloat = 0,
        preeditSlotWidths: [CGFloat] = [],
        strokeFilter: StrokeFilter? = nil,
        candidateWidth: (String) -> CGFloat
    ) -> [LayoutKey] {
        keys.removeAll(keepingCapacity: true)
        sideLimit = 0
        stripLimit = 0
        gridLimit = 0
        if !expanded || strokeFilter?.active != true || !MigalaPanels.isChinese(panel)
            || !state.composition.supportsStrokeFilter(in: state.settings.chineseMode) || !state.voiceStatus.isEmpty {
            strokeCandidates = []
            strokeQuery = nil
            strokeIndices = []
        }

        let oneHanded = state.settings.oneHanded
        let useOneHanded = oneHanded != .off && width >= 260 * pt
        let activeWidth = useOneHanded ? width * 0.82 : width
        let offsetX = (useOneHanded && oneHanded == .right) ? (width - activeWidth) : 0

        if !state.voiceStatus.isEmpty {
            buildVoicePanel(width: activeWidth, height: height, state: state)
        } else {
            switch panel {
            case MigalaPanels.chinese:
                buildChineseT9(
                    width: activeWidth, height: height, state: state, expanded: expanded,
                    sideOffset: sideOffset, stripOffset: stripOffset, gridOffset: gridOffset,
                    preeditSlotWidths: preeditSlotWidths, strokeFilter: strokeFilter, candidateWidth: candidateWidth
                )
            case MigalaPanels.fullPinyin:
                buildFullPinyin(
                    width: activeWidth, height: height, state: state, expanded: expanded,
                    sideOffset: sideOffset, strokeFilter: strokeFilter,
                    shift: shift, stripOffset: stripOffset, gridOffset: gridOffset,
                    preeditSlotWidths: preeditSlotWidths, candidateWidth: candidateWidth
                )
            case MigalaPanels.english:
                buildEnglish(
                    width: activeWidth, height: height, state: state, expanded: expanded,
                    shift: shift, stripOffset: stripOffset, gridOffset: gridOffset,
                    candidateWidth: candidateWidth
                )
            case MigalaPanels.number:
                buildNumber(width: activeWidth, height: height, state: state, sideOffset: sideOffset)
            case MigalaPanels.symbols:
                buildSymbols(width: activeWidth, height: height, state: state, symbolTab: symbolTab)
            case MigalaPanels.edit:
                buildEditPad(width: activeWidth, height: height, state: state)
            case MigalaPanels.phrases:
                buildQuickPhrases(width: activeWidth, height: height, state: state, gridOffset: gridOffset)
            default:
                buildChineseT9(
                    width: activeWidth, height: height, state: state, expanded: expanded,
                    sideOffset: sideOffset, stripOffset: stripOffset, gridOffset: gridOffset,
                    preeditSlotWidths: preeditSlotWidths, candidateWidth: candidateWidth
                )
            }
        }

        if offsetX != 0 {
            for i in keys.indices {
                let k = keys[i]
                keys[i] = LayoutKey(
                    label: k.label,
                    bounds: k.bounds.offsetBy(dx: offsetX, dy: 0),
                    action: k.action,
                    secondaryAction: k.secondaryAction,
                    hint: k.hint,
                    activeFinals: k.activeFinals,
                    cornerHint: k.cornerHint,
                    gesture: k.gesture,
                    control: k.control,
                    accent: k.accent,
                    plain: k.plain,
                    mutedText: k.mutedText,
                    typoHighlight: k.typoHighlight,
                    clip: k.clip?.offsetBy(dx: offsetX, dy: 0)
                )
            }
        }

        if useOneHanded {
            let gutterLeft = oneHanded == .left ? activeWidth : 0
            let gutterRight = oneHanded == .left ? width : offsetX
            keys.append(LayoutKey(
                label: oneHanded == .left ? "⇥" : "⇤",
                bounds: CGRect(x: gutterLeft, y: headerHeight, width: gutterRight - gutterLeft, height: height - headerHeight),
                action: .setOneHanded(.off),
                control: "one_handed_expand",
                plain: true
            ))
        }
        return keys
    }

    // MARK: - Minimal Floating Voice Panel (`v1.2.2`)

    private func buildVoicePanel(width: CGFloat, height: CGFloat, state: KeyboardUiState) {
        let btnH = min(66 * pt, height * 0.34)
        let btnBottom = max(height - 14 * pt, btnH)
        let btnTop = max(btnBottom - btnH, 8 * pt)
        let pad = 10 * pt
        let cancelRight = width * 0.285
        let primaryLeft = width * 0.30
        let primaryRight = width * 0.70
        let backLeft = width * 0.715

        keys.append(LayoutKey(
            label: "取消",
            bounds: CGRect(x: pad, y: btnTop, width: cancelRight - pad, height: btnBottom - btnTop),
            action: .voiceCancel,
            control: "voice_panel_cancel"
        ))

        if !state.privateInput {
            if state.voiceNeedsBootstrap {
                keys.append(LayoutKey(
                    label: "一键激活",
                    bounds: CGRect(x: primaryLeft, y: btnTop, width: primaryRight - primaryLeft, height: btnBottom - btnTop),
                    action: .voiceBootstrap,
                    control: "voice_panel_bootstrap",
                    accent: true
                ))
            } else {
                keys.append(LayoutKey(
                    label: "🎤",
                    bounds: CGRect(x: primaryLeft, y: btnTop, width: primaryRight - primaryLeft, height: btnBottom - btnTop),
                    action: .voice,
                    control: "voice_panel_primary",
                    accent: true
                ))
            }
        }

        keys.append(LayoutKey(
            label: "返回键盘",
            bounds: CGRect(x: backLeft, y: btnTop, width: width - pad - backLeft, height: btnBottom - btnTop),
            action: state.voiceRecording ? .voice : .voiceCancel,
            control: "voice_panel_back"
        ))
    }

    // MARK: - Top Toolbar & Chinese Header

    private func buildToolbar(width: CGFloat, state: KeyboardUiState) {
        let padX = 5 * pt
        let iconW = 38 * pt
        let top = 4 * pt
        let h = headerHeight - 8 * pt

        var leftCursor = padX
        if state.needsInputModeSwitchKey {
            keys.append(LayoutKey(
                label: "🌐",
                bounds: CGRect(x: leftCursor, y: top, width: iconW, height: h),
                action: .nextInputMode,
                control: "globe_switch",
                plain: true
            ))
            leftCursor += iconW + 2 * pt
        }

        if state.allowChinese && !state.privateInput {
            keys.append(LayoutKey(
                label: "\(state.settings.chineseMode.shortLabel) ▾",
                bounds: CGRect(x: leftCursor, y: top, width: iconW, height: h),
                control: "mode_icon",
                plain: true
            ))
            leftCursor += iconW + 4 * pt
        }

        var rightCursor = width - padX
        keys.append(LayoutKey(
            label: "⌄",
            bounds: CGRect(x: rightCursor - iconW, y: top, width: iconW, height: h),
            action: .dismissKeyboard,
            control: "tool_dismiss",
            plain: true
        ))
        rightCursor -= iconW + 1 * pt

        if !state.privateInput {
            keys.append(LayoutKey(
                label: "🎤",
                bounds: CGRect(x: rightCursor - iconW, y: top, width: iconW, height: h),
                action: .voice,
                control: "toolbar_mic",
                plain: true
            ))
            rightCursor -= iconW + 1 * pt
        }

        if rightCursor - leftCursor >= iconW * 3 + 6 * pt {
            keys.append(LayoutKey(
                label: "单手",
                bounds: CGRect(x: rightCursor - iconW, y: top, width: iconW, height: h),
                action: .setOneHanded(state.settings.oneHanded.next()),
                control: "tool_one_handed",
                accent: state.settings.oneHanded != .off,
                plain: true
            ))
            rightCursor -= iconW + 1 * pt
        }

        if rightCursor - leftCursor >= iconW * 2 + 4 * pt {
            keys.append(LayoutKey(
                label: "编辑",
                bounds: CGRect(x: rightCursor - iconW, y: top, width: iconW, height: h),
                action: .switchPanel(MigalaPanels.edit),
                control: "tool_edit",
                plain: true
            ))
            rightCursor -= iconW + 1 * pt
        }

        if !state.privateInput && rightCursor - leftCursor >= iconW + 4 * pt {
            keys.append(LayoutKey(
                label: "短语",
                bounds: CGRect(x: rightCursor - iconW, y: top, width: iconW, height: h),
                action: .switchPanel(MigalaPanels.phrases),
                control: "tool_phrases",
                plain: true
            ))
            rightCursor -= iconW + 4 * pt
        }

        if let clip = state.clipboardSuggestion, !clip.isEmpty, !state.privateInput, (rightCursor - leftCursor) >= 76 * pt {
            let dismissW = 24 * pt
            let maxPillW = min(rightCursor - leftCursor, 160 * pt)
            let pillRight = leftCursor + maxPillW
            keys.append(LayoutKey(
                label: "粘贴: \(clip)",
                bounds: CGRect(x: leftCursor, y: top + 3 * pt, width: maxPillW - dismissW, height: h - 6 * pt),
                action: .pasteClipboard,
                control: "clipboard_paste",
                accent: true,
                plain: true
            ))
            keys.append(LayoutKey(
                label: "×",
                bounds: CGRect(x: pillRight - dismissW, y: top + 3 * pt, width: dismissW, height: h - 6 * pt),
                action: .dismissClipboard,
                control: "clipboard_dismiss",
                plain: true,
                mutedText: true
            ))
        }
    }

    private func buildChineseHeader(
        width: CGFloat,
        height: CGFloat,
        state: KeyboardUiState,
        expanded: Bool,
        stripOffset: CGFloat,
        gridOffset: CGFloat,
        preeditSlotWidths: [CGFloat],
        showPreedit: Bool = false,
        gridLeft: CGFloat,
        strokeFilter: StrokeFilter? = nil,
        candidateWidth: (String) -> CGFloat
    ) -> Bool {
        if !state.composition.active && state.composition.candidates.isEmpty {
            if state.predictions.isEmpty {
                buildToolbar(width: width, state: state)
                return false
            }
            var stripLeft = 4 * pt
            if state.allowChinese && !state.privateInput {
                keys.append(LayoutKey(label: "\(state.settings.chineseMode.shortLabel) ▾",
                    bounds: CGRect(x: stripLeft, y: 3 * pt, width: 36 * pt, height: headerHeight - 6 * pt),
                    control: "mode_icon", plain: true))
                stripLeft += 38 * pt
            }
            let clearW = 36 * pt
            let stripRight = max(stripLeft, width - clearW - 2 * pt)
            let stripRect = CGRect(x: stripLeft, y: 0, width: stripRight - stripLeft, height: headerHeight)
            let widths = state.predictions.map { word -> CGFloat in
                return min(max(candidateWidth(word), 44 * pt), max(44 * pt, stripRect.width))
            }
            let sumW = widths.reduce(0, +)
            stripLimit = max(0, sumW - stripRect.width)
            let clampedOffset = min(max(stripOffset, 0), stripLimit)
            var left = stripLeft - clampedOffset
            for (idx, word) in state.predictions.enumerated() {
                let w = widths[idx]
                let right = left + w
                if right > stripLeft && left < stripRight {
                    keys.append(LayoutKey(
                        label: word,
                        bounds: CGRect(x: left, y: 0, width: w, height: headerHeight),
                        action: .selectPrediction(word),
                        gesture: .stripScroll,
                        accent: idx == 0,
                        plain: true,
                        clip: stripRect
                    ))
                }
                left = right
            }
            keys.append(LayoutKey(
                label: "×",
                bounds: CGRect(x: stripRight, y: 0, width: width - stripRight, height: headerHeight),
                action: .dismissPredictions(state.predictionId),
                control: "clear_predictions",
                plain: true,
                mutedText: true
            ))
            return false
        }

        // Top compact 14pt pinyin strip is drawn purely visually in KeyboardCanvasView so upper-header
        // thumb taps NEVER misfire `focusSlot` or hit a dead zone; every candidate & `[∨]` gets the
        // full `0..headerHeight` (`50pt`) vertical touch hit-box!
        let menuWidth: CGFloat = state.allowChinese && !state.privateInput ? 36 * pt : 0
        if menuWidth > 0 {
            let right = width - (state.composition.candidates.isEmpty ? 56 : 42) * pt
            keys.append(LayoutKey(label: "\(state.settings.chineseMode.shortLabel) ▾",
                bounds: CGRect(x: right - menuWidth, y: preeditHeight, width: menuWidth, height: headerHeight - preeditHeight),
                control: "mode_icon", plain: true))
        }
        let candidates = state.composition.candidates
        let indices = (expanded ? strokeFilter : nil).flatMap { filter in
            filter.active ? filteredIndices(candidates, filter: filter, syllables: state.composition.syllableCount) : nil
        } ?? Array(candidates.indices)
        if !candidates.isEmpty {
            let edge = max(0, width - 42 * pt - menuWidth)
            let stripRect = CGRect(x: 0, y: 0, width: edge, height: headerHeight)
            let widths = indices.map { index -> CGFloat in
                let cand = candidates[index]
                return min(max(candidateWidth(cand.text), 46 * pt), max(46 * pt, edge))
            }
            stripLimit = max(0, widths.reduce(0, +) - edge)
            let clamped = min(max(stripOffset, 0), stripLimit)
            var left = -clamped
            for (displayIndex, index) in indices.enumerated() {
                let cand = candidates[index]
                let w = widths[displayIndex]
                let right = left + w
                if right > 0 && left < edge {
                    keys.append(LayoutKey(
                        label: cand.text,
                        bounds: CGRect(x: left, y: 0, width: w, height: headerHeight),
                        action: .select(index: index, candidate: cand, version: state.inputVersion == 0 ? nil : state.inputVersion),
                        gesture: .stripScroll,
                        accent: displayIndex == 0 || cand.pinned,
                        plain: true,
                        typoHighlight: cand.corrected,
                        clip: stripRect
                    ))
                }
                left = right
            }
            keys.append(LayoutKey(
                label: expanded ? "∧" : "∨",
                bounds: CGRect(x: edge + menuWidth, y: 0, width: width - edge - menuWidth, height: headerHeight),
                control: "expand",
                plain: true
            ))
        } else if state.composition.active {
            keys.append(LayoutKey(
                label: "清空",
                bounds: CGRect(x: width - 56 * pt, y: 0, width: 50 * pt, height: headerHeight),
                action: .clear,
                plain: true,
                mutedText: true
            ))
        }

        if expanded && !candidates.isEmpty {
            let gridTop = strokeFilter.map { buildStrokeControls(left: gridLeft, right: width, filter: $0, syllables: state.composition.syllableCount) } ?? headerHeight
            let viewport = CGRect(x: gridLeft, y: gridTop, width: width - gridLeft, height: height - gridTop)
            let availableWidth = max(1, viewport.width)
            let minHeight = 42 * pt
            let columns = max(1, Int(availableWidth / (76 * pt)))
            let cellWidth = availableWidth / CGFloat(columns)
            var cells: [CGRect] = []
            var rowStart = 0
            var occupiedColumns = 0
            var rowHeight = minHeight
            var rowTop = gridTop

            func finishRow() {
                for index in rowStart..<cells.count { cells[index].size.height = rowHeight }
                rowTop += rowHeight
                rowStart = cells.count
                occupiedColumns = 0
                rowHeight = minHeight
            }

            for (displayIndex, index) in indices.enumerated() {
                let candidate = candidates[index]
                let label = candidate.text
                let bold = displayIndex == 0 || candidate.pinned
                let desiredWidth = expandedCandidateWidth?(label, bold) ?? candidateWidth(label)
                let span = label.contains(where: \.isNewline) ? columns :
                    min(columns, max(1, Int(ceil(desiredWidth / cellWidth))))
                if occupiedColumns + span > columns { finishRow() }
                let left = gridLeft + CGFloat(occupiedColumns) * cellWidth
                let cellSpan = min(CGFloat(span) * cellWidth, width - left)
                if span == columns {
                    rowHeight = max(rowHeight, expandedCandidateHeight(label, bold, cellSpan))
                }
                cells.append(CGRect(x: left, y: rowTop, width: cellSpan, height: rowHeight))
                occupiedColumns += span
            }
            finishRow()
            gridLimit = max(0, rowTop - height)
            let offset = min(max(gridOffset, 0), gridLimit)
            // Flush the drag region underneath the candidate cells, including unused row space.
            keys.append(LayoutKey(label: "", bounds: viewport, gesture: .gridScroll, control: "candidate_grid_background"))
            for (displayIndex, (index, cell)) in zip(indices, cells).enumerated() {
                let bounds = cell.offsetBy(dx: 0, dy: -offset)
                guard bounds.maxY > viewport.minY, bounds.minY < viewport.maxY else { continue }
                let candidate = candidates[index]
                keys.append(LayoutKey(
                    label: candidate.text,
                    bounds: bounds,
                    action: .select(index: index, candidate: candidate, version: state.inputVersion == 0 ? nil : state.inputVersion),
                    gesture: .gridScroll,
                    accent: displayIndex == 0 || candidate.pinned,
                    plain: true,
                    typoHighlight: candidate.corrected,
                    clip: viewport
                ))
            }
            if indices.isEmpty {
                keys.append(LayoutKey(
                    label: "无匹配 · 清除筛选",
                    bounds: CGRect(x: gridLeft, y: gridTop, width: width - gridLeft, height: min(height - gridTop, 44 * pt)),
                    control: "stroke_clear_empty",
                    plain: true
                ))
            }
            return true
        }
        return false
    }

    private func filteredIndices(_ candidates: [Candidate], filter: StrokeFilter, syllables: Int) -> [Int] {
        if strokeQuery == filter && strokeSyllables == syllables && strokeCandidates == candidates { return strokeIndices }
        let masks = filter.strokes.map { UInt8(1 << ($0 - 1)) }
        var matched: [Int] = []
        var unknown: [Int] = []
        var segmented: [Int] = []
        candidateLoop: for (index, candidate) in candidates.enumerated() {
            guard candidate.kind != .extension else { continue }
            // Partial candidates remain available for segmented input.
            if candidate.kind == .prefix || candidate.consumedSyllables < syllables {
                segmented.append(index)
                continue
            }
            // A full-span candidate can still have a reading that does not map one-to-one to its text.
            if candidate.consumedSyllables != syllables || candidate.text.unicodeScalars.count != syllables {
                unknown.append(index)
                continue
            }
            var allKnown = true
            for (slot, mask) in masks.enumerated() {
                let strokes = MigalaCoreBridge.candidateFirstStrokes(candidate, slot: slot)
                if strokes == 0 { allKnown = false }
                else if strokes & mask == 0 { continue candidateLoop }
            }
            if allKnown { matched.append(index) }
            else { unknown.append(index) }
        }
        strokeCandidates = candidates
        strokeQuery = filter
        strokeSyllables = syllables
        strokeIndices = matched + unknown + segmented
        return strokeIndices
    }

    private func buildStrokeControls(left: CGFloat, right: CGFloat, filter: StrokeFilter, syllables: Int) -> CGFloat {
        let rowHeight = 44 * pt
        let labels = ["㇐", "丨", "丿", "丶", "𠃍"]
        func add(_ label: String, _ start: CGFloat, _ end: CGFloat, row: Int, control: String, selected: Bool = false) {
            keys.append(LayoutKey(label: label, bounds: CGRect(x: start, y: headerHeight + CGFloat(row) * rowHeight, width: end - start, height: rowHeight), control: control, accent: selected, plain: true))
        }
        let count = filter.strokes.count
        let summary = (count > 3 ? "…" : "") + filter.strokes.suffix(3).map { labels[$0 - 1] }.joined()
        let available = right - left
        let clearLeft = right - max(rowHeight, available * 0.3)
        if count >= syllables {
            add("\(summary) · 撤销", left, clearLeft, row: 0, control: "stroke_undo", selected: true)
            add("清除", clearLeft, right, row: 0, control: "stroke_clear")
            return headerHeight + rowHeight
        }
        let slotLabel = "第\(count + 1)字"
        let status = filter.active ? "\(slotLabel) \(summary) ↶" : "首笔 · \(slotLabel)"
        let statusControl = filter.active ? "stroke_undo" : "stroke_status"
        if available >= rowHeight * CGFloat(labels.count) {
            add(status, left, filter.active ? clearLeft : right, row: 0, control: statusControl, selected: filter.active)
            if filter.active { add("清除", clearLeft, right, row: 0, control: "stroke_clear") }
            let step = available / CGFloat(labels.count)
            for (index, label) in labels.enumerated() {
                add(label, left + CGFloat(index) * step, left + CGFloat(index + 1) * step, row: 1, control: "stroke:\(index + 1)")
            }
        } else {
            // Keep the five touch targets across two rows on narrow one-handed layouts.
            let step = available / 3
            let compactStatus = filter.active ? "\(slotLabel) ↶" : slotLabel
            add(compactStatus, left, left + step, row: 0, control: statusControl, selected: filter.active)
            for (index, label) in labels.enumerated() {
                let column = CGFloat((index + 1) % 3)
                add(label, left + column * step, left + (column + 1) * step, row: (index + 1) / 3, control: "stroke:\(index + 1)")
            }
        }
        return headerHeight + rowHeight * 2
    }

    // MARK: - T9 Chinese (`t9_cn`)

    private struct SideItem {
        let label: String
        let action: KeyboardAction?
        let muted: Bool
        let locked: Bool
    }

    private func padSideToFour(_ items: [SideItem]) -> [SideItem] {
        guard items.count < 4 else { return items }
        var out = items
        for punct in fallbackFourPunct {
            if out.count >= 4 { break }
            if !out.contains(where: { $0.label == punct }) {
                out.append(SideItem(label: punct, action: .text(punct), muted: !items.isEmpty, locked: false))
            }
        }
        while out.count < 4 {
            out.append(SideItem(label: "·", action: .text("·"), muted: true, locked: false))
        }
        return out
    }

    private func buildSideColumn(_ items: [SideItem], width: CGFloat, top: CGFloat, height: CGFloat, offset: CGFloat, visibleSlots: Int = 4) {
        guard !items.isEmpty else { return }
        let slotH = height / CGFloat(max(1, visibleSlots))
        let viewport = CGRect(x: 0, y: top, width: width, height: height)
        sideLimit = max(0, CGFloat(items.count) * slotH - height)
        let clamped = min(max(offset, 0), sideLimit)
        let eps = 0.5 * pt

        for (idx, item) in items.enumerated() {
            let y = top + CGFloat(idx) * slotH - clamped
            if y + slotH > top + eps && y < top + height - eps {
                keys.append(LayoutKey(
                    label: item.label,
                    bounds: CGRect(x: 0, y: y, width: width, height: slotH),
                    action: item.action,
                    gesture: .sideScroll,
                    control: "side_rail",
                    accent: item.locked,
                    mutedText: item.muted,
                    clip: viewport
                ))
            }
        }
    }

    private func buildChineseT9(
        width: CGFloat,
        height: CGFloat,
        state: KeyboardUiState,
        expanded: Bool,
        sideOffset: CGFloat,
        stripOffset: CGFloat,
        gridOffset: CGFloat,
        preeditSlotWidths: [CGFloat],
        strokeFilter: StrokeFilter? = nil,
        candidateWidth: (String) -> CGFloat
    ) {
        let top = headerHeight
        let row = max(0, height - top) / 4.0
        let x: [CGFloat] = [0.0, Self.bottomNumRight, 0.384, 0.610, Self.bottomLangRight, 1.0].map { $0 * width }
        let comp = state.composition
        let isQuanpin = state.settings.chineseMode == .t9Quanpin

        let rawSide: [SideItem]
        if comp.digits.isEmpty {
            rawSide = punctuation.map { SideItem(label: $0, action: .text($0), muted: false, locked: false) }
        } else if !comp.pinyinChoices.isEmpty {
            rawSide = comp.pinyinChoices.map { choice in
                let isLocked = comp.locks[choice.slot] == choice.spelling
                return SideItem(label: choice.spelling, action: .lock(choice), muted: false, locked: isLocked)
            }
        } else if isQuanpin, let lastDigit = comp.digits.last {
            rawSide = [SideItem(label: String(lastDigit), action: nil, muted: true, locked: false)]
        } else if let lastDigit = comp.digits.last {
            rawSide = [SideItem(label: String(lastDigit), action: nil, muted: true, locked: false)]
                + initials(for: lastDigit, state: state).map { SideItem(label: $0, action: nil, muted: true, locked: false) }
        } else {
            rawSide = []
        }
        let sideRows: CGFloat = (expanded && !comp.candidates.isEmpty) ? 4.0 : 3.0
        buildSideColumn(padSideToFour(rawSide), width: x[1], top: top, height: row * sideRows, offset: sideOffset, visibleSlots: 4)

        let visibleStrokeFilter = comp.supportsStrokeFilter(in: state.settings.chineseMode) ? strokeFilter : nil
        if buildChineseHeader(
            width: width, height: height, state: state, expanded: expanded,
            stripOffset: stripOffset, gridOffset: gridOffset,
            preeditSlotWidths: preeditSlotWidths, showPreedit: true, gridLeft: x[1], strokeFilter: visibleStrokeFilter, candidateWidth: candidateWidth
        ) {
            return
        }

        func cell(_ col: Int, _ line: Int, lines: Int = 1) -> CGRect {
            CGRect(x: x[col], y: top + CGFloat(line) * row, width: x[col + 1] - x[col], height: CGFloat(lines) * row)
        }

        for index in 0..<9 {
            let digit = index + 1
            let directDigit = KeyboardAction.text(String(digit))
            if isQuanpin {
                let label = state.settings.showKeyHints ? t9Labels[index] : "\(digit)"
                let hint = state.settings.showKeyHints ? t9QuanpinHints[index] : ""
                keys.append(LayoutKey(
                    label: label,
                    bounds: cell(1 + index % 3, index / 3),
                    action: .digit(digit),
                    secondaryAction: directDigit,
                    hint: hint
                ))
            } else {
                let custom = (state.schemeHints?.digits.count ?? 0) > digit ? state.schemeHints?.digits[digit] : nil
                let customInitials = (custom?.initials ?? "").split(separator: " ").map(String.init)
                let label = state.settings.showKeyHints ? t9Labels[index] : "\(digit)"
                let hint: String
                if let rawFinalsStr = custom?.finals {
                    let rawFinals = rawFinalsStr.split(separator: " ").map(String.init)
                    let zeroPrefix = customInitials.contains("零") ? ["零"] : []
                    var dedup: [String] = []
                    for item in zeroPrefix + rawFinals.filter({ !hiddenFinals.contains($0) }) where !dedup.contains(item) {
                        dedup.append(item)
                    }
                    hint = dedup.joined(separator: " ")
                } else {
                    hint = shuangpinHints[index]
                }
                let corner: String
                if custom == nil {
                    corner = cornerHints[digit] ?? ""
                } else {
                    let std = t9StandardLetters[digit]
                    corner = customInitials.filter { item in
                        cornerInitials.contains(item) || (item != "零" && item.count == 1 && !std.contains(item))
                    }.joined(separator: " ")
                }
                keys.append(LayoutKey(
                    label: label,
                    bounds: cell(1 + index % 3, index / 3),
                    action: .digit(digit),
                    secondaryAction: directDigit,
                    hint: state.settings.showKeyHints ? hint : "",
                    cornerHint: state.settings.showKeyHints ? corner : ""
                ))
            }
        }

        let bottomY = top + 3 * row
        let numR = width * Self.bottomNumRight
        let symR = width * Self.bottomSymRight
        let spaceR = width * Self.bottomSpaceRight
        let langR = width * Self.bottomLangRight

        keys.append(LayoutKey(
            label: "123",
            bounds: CGRect(x: 0, y: bottomY, width: numR, height: row),
            action: .switchPanel(MigalaPanels.number),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "符",
            bounds: CGRect(x: numR, y: bottomY, width: symR - numR, height: row),
            action: .switchPanel(MigalaPanels.symbols),
            secondaryAction: .text("，"),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "空格",
            bounds: CGRect(x: symR, y: bottomY, width: spaceR - symR, height: row),
            action: .text(" "),
            secondaryAction: .text("0"),
            gesture: .cursorAndSpaceVoice,
            control: "space_key"
        ))
        keys.append(LayoutKey(
            label: "中 / 英",
            bounds: CGRect(x: spaceR, y: bottomY, width: langR - spaceR, height: row),
            action: .switchPanel(MigalaPanels.english),
            secondaryAction: .text("。"),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "⌫",
            bounds: cell(4, 0),
            action: .backspace,
            gesture: .backspace,
            control: "backspace_key"
        ))
        keys.append(LayoutKey(
            label: "清空",
            bounds: cell(4, 1),
            action: .clear,
            control: "clear_key"
        ))
        keys.append(makeEnterKey(state: state, bounds: cell(4, 2, lines: 2), composingConfirm: true))
    }

    // MARK: - 26-Key Chinese (`qwerty_cn`) & English (`qwerty_en`)

    private func buildFullPinyin(
        width: CGFloat,
        height: CGFloat,
        state: KeyboardUiState,
        expanded: Bool,
        sideOffset: CGFloat,
        strokeFilter: StrokeFilter?,
        shift: KeyboardShiftState,
        stripOffset: CGFloat,
        gridOffset: CGFloat,
        preeditSlotWidths: [CGFloat],
        candidateWidth: (String) -> CGFloat
    ) {
        let mode = state.settings.chineseMode
        let top = headerHeight
        let row = max(0, height - top) / 4.0
        let composition = state.composition
        let readings = mode.isFourteen && !composition.pinyinChoices.isEmpty && !composition.candidates.isEmpty
        // Only the expanded candidate grid shares space with the reading list.
        let side = readings && expanded ? max(48 * pt, width * 0.15) : 0
        if side > 0 {
            let items = composition.pinyinChoices.map { choice in
                SideItem(label: choice.spelling, action: .lock(choice), muted: false, locked: composition.locks[choice.slot] == choice.spelling)
            }
            buildSideColumn(items, width: side, top: top, height: row * 4, offset: sideOffset, visibleSlots: min(4, items.count))
        }
        let gridOpen = buildChineseHeader(
            width: width, height: height, state: state, expanded: expanded,
            stripOffset: stripOffset, gridOffset: gridOffset,
            preeditSlotWidths: preeditSlotWidths, showPreedit: true, gridLeft: side,
            strokeFilter: composition.supportsStrokeFilter(in: mode) ? strokeFilter : nil, candidateWidth: candidateWidth
        )
        if readings && strokeFilter?.active != true {
            keys.append(LayoutKey(label: expanded ? "收起 ▴" : "选音 ▾",
                                  bounds: CGRect(x: 0, y: 0, width: 46 * pt, height: preeditHeight), control: "readings"))
        }
        if gridOpen { return }
        let isDouble = mode.isLetterShuangpin
        if isDouble && hintMode != mode {
            qwertyHints = MigalaCoreBridge.qwertyHints(mode)
            hintMode = mode
        }
        let raw = state.composition.preedit.replacingOccurrences(of: "'", with: "")
        let pending = isDouble && raw.count % 2 == 1
        let show = isDouble && state.settings.shuangpinHints
        let idle = show ? qwertyHints[""] : nil
        let legal = show && pending ? qwertyHints[String(raw.suffix(1))] : nil
        let onsets: Set<String> = ["零", "zh", "ch", "sh"]
        func mnemonic(_ token: Character) -> (text: String, active: Set<String>, corner: String) {
            guard let reading = idle?[String(token)] else { return ("", [], "") }
            var parts: [String] = []
            for item in reading.components(separatedBy: CharacterSet(charactersIn: "/·\n")) where !item.isEmpty && !parts.contains(item) {
                parts.append(item)
            }
            var finals = parts.filter { !onsets.contains($0) }
            var active: Set<String> = []
            // A zero-initial code may have its own spelling on this key.
            for item in (legal?[String(token)] ?? "").split(separator: "/") {
                let name = item == "ue" && finals.contains("üe") ? "üe" : String(item)
                active.insert(name)
                if !finals.contains(name) { finals.append(name) }
            }
            if mode.isFourteen { finals.removeAll { $0.count == 1 && "aeiouü".contains($0) } }
            return (finals.joined(separator: " "), active.intersection(finals), parts.filter(onsets.contains).joined(separator: " "))
        }
        func utilityKey(_ bounds: CGRect) -> LayoutKey {
            let kind = composition.utility(in: mode)
            let action = KeyboardAction.utility(kind, state.inputVersion, mode)
            switch kind {
            case .clear: return LayoutKey(label: "清空", bounds: bounds, action: action, control: "fn_key")
            case .split: return LayoutKey(label: "分词", bounds: bounds, action: action, control: "fn_key")
            default:
                return LayoutKey(label: "，", bounds: bounds, action: action,
                                 secondaryAction: .utility(.period, state.inputVersion, mode),
                                 cornerHint: state.settings.showKeyHints ? "。" : "")
            }
        }
        if mode.isFourteen {
            func cell(_ line: Int, _ column: Int) -> CGRect {
                let unit = width / (line == 2 ? 6 : 5)
                return CGRect(x: CGFloat(column) * unit, y: top + CGFloat(line) * row, width: unit, height: row)
            }
            for (index, group) in mode.groups.enumerated() {
                guard let token = group.first else { continue }
                let hint = mnemonic(token)
                keys.append(LayoutKey(label: group, bounds: cell(index / 5, index % 5 + (index >= 10 ? 1 : 0)),
                                      action: .pinyin(token), hint: hint.text, activeFinals: hint.active,
                                      cornerHint: hint.corner, control: "group_letter"))
            }
            keys.append(utilityKey(cell(2, 0)))
            keys.append(LayoutKey(label: "⌫", bounds: cell(2, 5), action: .backspace, gesture: .backspace, control: "backspace_key"))
        } else {
            let unit = width / 10.0
            let middle = isDouble && qwertyHints[""]?[";"] != nil ? "asdfghjkl;" : "asdfghjkl"
            for (line, letters) in ["qwertyuiop", middle, "zxcvbnm"].enumerated() {
                let chars = Array(letters)
                let start = (width - CGFloat(chars.count) * unit) / 2.0
                for (idx, letter) in chars.enumerated() {
                    let ch: Character = isDouble || shift == .lower ? letter : Character(letter.uppercased())
                    let sec = idx < qwertyRowSecondary[line].count ? qwertyRowSecondary[line][idx] : nil
                    let hint = mnemonic(letter)
                    keys.append(LayoutKey(
                        label: String(ch),
                        bounds: CGRect(x: start + CGFloat(idx) * unit, y: top + CGFloat(line) * row, width: unit, height: row),
                        action: .pinyin(ch),
                        secondaryAction: sec.map { .text($0) },
                        hint: hint.text, activeFinals: hint.active,
                        cornerHint: (!show && state.settings.showKeyHints && line == 0) ? (sec ?? "") : hint.corner,
                        control: show ? "sp_letter" : ""
                    ))
                }
            }

            if isDouble {
                keys.append(utilityKey(CGRect(x: 0, y: top + 2 * row, width: unit * 1.5, height: row)))
            } else if !state.composition.active || shift != .lower {
                keys.append(LayoutKey(
                    label: shift == .caps ? "⇪" : "⇧",
                    bounds: CGRect(x: 0, y: top + 2 * row, width: unit * 1.5, height: row),
                    control: "shift",
                    accent: shift != .lower
                ))
            } else {
                keys.append(LayoutKey(
                    label: "分词",
                    bounds: CGRect(x: 0, y: top + 2 * row, width: unit * 1.5, height: row),
                    action: .pinyin("'"),
                    control: "fn_key"
                ))
            }

            keys.append(LayoutKey(
                label: "⌫",
                bounds: CGRect(x: width - unit * 1.5, y: top + 2 * row, width: unit * 1.5, height: row),
                action: .backspace,
                gesture: .backspace,
                control: "backspace_key"
            ))
        }

        let bottomY = top + 3 * row
        let numR = width * Self.bottomNumRight
        let symR = width * Self.bottomSymRight
        let spaceR = width * Self.bottomSpaceRight
        let langR = width * Self.bottomLangRight

        keys.append(LayoutKey(
            label: "123",
            bounds: CGRect(x: 0, y: bottomY, width: numR, height: row),
            action: .switchPanel(MigalaPanels.number),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "符",
            bounds: CGRect(x: numR, y: bottomY, width: symR - numR, height: row),
            action: .switchPanel(MigalaPanels.symbols),
            secondaryAction: .text("，"),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "空格",
            bounds: CGRect(x: symR, y: bottomY, width: spaceR - symR, height: row),
            action: .text(" "),
            gesture: .cursorAndSpaceVoice,
            control: "space_key"
        ))
        keys.append(LayoutKey(
            label: "中 / 英",
            bounds: CGRect(x: spaceR, y: bottomY, width: langR - spaceR, height: row),
            action: .switchPanel(MigalaPanels.english),
            secondaryAction: .text("。"),
            control: "fn_key"
        ))
        keys.append(makeEnterKey(state: state, bounds: CGRect(x: langR, y: bottomY, width: width - langR, height: row), composingConfirm: true))
    }

    private func buildEnglish(
        width: CGFloat,
        height: CGFloat,
        state: KeyboardUiState,
        expanded: Bool,
        shift: KeyboardShiftState,
        stripOffset: CGFloat,
        gridOffset: CGFloat,
        candidateWidth: (String) -> CGFloat
    ) {
        if buildChineseHeader(
            width: width, height: height, state: state, expanded: expanded,
            stripOffset: stripOffset, gridOffset: gridOffset,
            preeditSlotWidths: [], showPreedit: false, gridLeft: 0, candidateWidth: candidateWidth
        ) {
            return
        }
        let top = headerHeight
        let row = max(0, height - top) / 4.0
        let unit = width / 10.0

        for (line, letters) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
            let chars = Array(letters)
            let start = (width - CGFloat(chars.count) * unit) / 2.0
            for (idx, letter) in chars.enumerated() {
                let text = shift == .lower ? String(letter) : letter.uppercased()
                let sec = enRowSecondary[line][idx]
                keys.append(LayoutKey(
                    label: text,
                    bounds: CGRect(x: start + CGFloat(idx) * unit, y: top + CGFloat(line) * row, width: unit, height: row),
                    action: .text(text),
                    secondaryAction: .text(sec),
                    cornerHint: (state.settings.showKeyHints && line == 0) ? sec : ""
                ))
            }
        }

        keys.append(LayoutKey(
            label: shift == .caps ? "⇪" : "⇧",
            bounds: CGRect(x: 0, y: top + 2 * row, width: unit * 1.5, height: row),
            control: "shift",
            accent: shift != .lower
        ))
        keys.append(LayoutKey(
            label: "⌫",
            bounds: CGRect(x: width - unit * 1.5, y: top + 2 * row, width: unit * 1.5, height: row),
            action: .backspace,
            gesture: .backspace,
            control: "backspace_key"
        ))

        let bottomY = top + 3 * row
        let numR = width * Self.bottomNumRight
        let symR = width * Self.bottomSymRight
        let spaceR = width * Self.bottomSpaceRight
        let langR = width * Self.bottomLangRight

        keys.append(LayoutKey(
            label: "123",
            bounds: CGRect(x: 0, y: bottomY, width: numR, height: row),
            action: .switchPanel(MigalaPanels.number),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "符",
            bounds: CGRect(x: numR, y: bottomY, width: symR - numR, height: row),
            action: .switchPanel(MigalaPanels.symbols),
            secondaryAction: .text(","),
            control: "fn_key"
        ))
        keys.append(LayoutKey(
            label: "space",
            bounds: CGRect(x: symR, y: bottomY, width: spaceR - symR, height: row),
            action: .text(" "),
            gesture: .cursorAndSpaceVoice,
            control: "space_key"
        ))
        if state.allowChinese {
            keys.append(LayoutKey(
                label: "中 / 英",
                bounds: CGRect(x: spaceR, y: bottomY, width: langR - spaceR, height: row),
                action: .switchPanel(MigalaPanels.chinese),
                secondaryAction: .text("."),
                control: "fn_key"
            ))
        } else {
            keys.append(LayoutKey(
                label: ".",
                bounds: CGRect(x: spaceR, y: bottomY, width: langR - spaceR, height: row),
                action: .text("."),
                secondaryAction: .text(",")
            ))
        }
        keys.append(makeEnterKey(state: state, bounds: CGRect(x: langR, y: bottomY, width: width - langR, height: row)))
    }

    // MARK: - Number Pad, Symbols, Edit Pad, Quick Phrases

    private func buildNumber(width: CGFloat, height: CGFloat, state: KeyboardUiState, sideOffset: CGFloat) {
        buildToolbar(width: width, state: state)
        let top = headerHeight
        let row = max(0, height - top) / 4.0
        let x: [CGFloat] = [0.0, Self.bottomNumRight, 0.384, 0.610, Self.bottomLangRight, 1.0].map { $0 * width }

        let sideRows: CGFloat = state.privateInput ? 4.0 : 3.0
        buildSideColumn(
            mathSymbols.map { SideItem(label: $0, action: .text($0), muted: false, locked: false) },
            width: x[1], top: top, height: row * sideRows, offset: sideOffset, visibleSlots: 4
        )
        for index in 0..<9 {
            let d = String(index + 1)
            let c = 1 + index % 3
            let r = index / 3
            keys.append(LayoutKey(label: d, bounds: CGRect(x: x[c], y: top + CGFloat(r) * row, width: x[c + 1] - x[c], height: row), action: .text(d)))
        }
        let bottomY = top + 3 * row
        if !state.privateInput {
            let symR = width * Self.bottomSymRight
            let spaceR = width * Self.bottomSpaceRight
            keys.append(LayoutKey(label: "返回", bounds: CGRect(x: 0, y: bottomY, width: x[1], height: row), action: .returnPanel, control: "fn_key"))
            keys.append(LayoutKey(label: "符", bounds: CGRect(x: x[1], y: bottomY, width: symR - x[1], height: row), action: .switchPanel(MigalaPanels.symbols), control: "fn_key"))
            keys.append(LayoutKey(label: "0", bounds: CGRect(x: symR, y: bottomY, width: spaceR - symR, height: row), action: .text("0")))
            keys.append(LayoutKey(label: ".", bounds: CGRect(x: spaceR, y: bottomY, width: x[4] - spaceR, height: row), action: .text("."), secondaryAction: .text(",")))
        } else {
            keys.append(LayoutKey(label: ".", bounds: CGRect(x: x[1], y: bottomY, width: x[2] - x[1], height: row), action: .text(".")))
            keys.append(LayoutKey(label: "0", bounds: CGRect(x: x[2], y: bottomY, width: x[3] - x[2], height: row), action: .text("0")))
            keys.append(LayoutKey(label: ",", bounds: CGRect(x: x[3], y: bottomY, width: x[4] - x[3], height: row), action: .text(",")))
        }
        keys.append(LayoutKey(label: "⌫", bounds: CGRect(x: x[4], y: top, width: x[5] - x[4], height: row), action: .backspace, gesture: .backspace, control: "backspace_key"))
        keys.append(LayoutKey(label: "空格", bounds: CGRect(x: x[4], y: top + row, width: x[5] - x[4], height: row), action: .text(" "), gesture: .cursorAndSpaceVoice, control: "space_key"))
        keys.append(makeEnterKey(state: state, bounds: CGRect(x: x[4], y: top + 2 * row, width: x[5] - x[4], height: 2 * row)))
    }

    private func buildSymbols(width: CGFloat, height: CGFloat, state: KeyboardUiState, symbolTab: Int) {
        let clampedTab = min(max(symbolTab, 0), symbolPages.count - 1)
        let tabW = width / CGFloat(symbolTabs.count)
        for (idx, name) in symbolTabs.enumerated() {
            keys.append(LayoutKey(
                label: name,
                bounds: CGRect(x: CGFloat(idx) * tabW, y: 0, width: tabW, height: headerHeight),
                control: "tab:\(idx)",
                accent: idx == clampedTab,
                plain: true
            ))
        }
        let items = symbolPages[clampedTab]
        let isPairedTab = clampedTab == 2
        let top = headerHeight
        let body = max(0, height - top)
        let rows = 4
        let cols = 7
        let cellW = width / CGFloat(cols)
        let cellH = body / CGFloat(rows + 1)

        for (idx, val) in items.prefix(rows * cols).enumerated() {
            let c = idx % cols
            let r = idx / cols
            let paired = isPairedTab && val.count >= 2
            keys.append(LayoutKey(
                label: val,
                bounds: CGRect(x: CGFloat(c) * cellW, y: top + CGFloat(r) * cellH, width: cellW, height: cellH),
                action: .text(val, cursorInsidePair: paired)
            ))
        }

        let footerY = top + CGFloat(rows) * cellH
        let numR = width * Self.bottomNumRight
        let symR = width * Self.bottomSymRight
        let spaceR = width * Self.bottomSpaceRight
        let langR = width * Self.bottomLangRight

        keys.append(LayoutKey(label: "123", bounds: CGRect(x: 0, y: footerY, width: numR, height: cellH), action: .switchPanel(MigalaPanels.number), control: "fn_key"))
        keys.append(LayoutKey(label: "返回", bounds: CGRect(x: numR, y: footerY, width: symR - numR, height: cellH), action: .returnPanel, control: "fn_key"))
        keys.append(LayoutKey(label: "空格", bounds: CGRect(x: symR, y: footerY, width: spaceR - symR, height: cellH), action: .text(" "), control: "space_key"))
        keys.append(LayoutKey(label: "⌫", bounds: CGRect(x: spaceR, y: footerY, width: langR - spaceR, height: cellH), action: .backspace, gesture: .backspace, control: "backspace_key"))
        keys.append(makeEnterKey(state: state, bounds: CGRect(x: langR, y: footerY, width: width - langR, height: cellH)))
    }

    private func buildEditPad(width: CGFloat, height: CGFloat, state: KeyboardUiState) {
        buildToolbar(width: width, state: state)
        let top = headerHeight
        let row = max(0, height - top) / 4.0
        let col = width / 4.0
        func cell(_ c: Int, _ r: Int, cols: Int = 1, rows: Int = 1) -> CGRect {
            CGRect(x: CGFloat(c) * col, y: top + CGFloat(r) * row, width: CGFloat(cols) * col, height: CGFloat(rows) * row)
        }
        keys.append(LayoutKey(label: "全选", bounds: cell(0, 0), action: .editCommand(.selectAll)))
        keys.append(LayoutKey(label: "⌃", bounds: cell(1, 0), action: .editCommand(.up)))
        keys.append(LayoutKey(label: "行首", bounds: cell(2, 0), action: .editCommand(.lineStart)))
        keys.append(LayoutKey(label: "⌫", bounds: cell(3, 0), action: .backspace, gesture: .backspace, control: "backspace_key"))

        keys.append(LayoutKey(label: "‹", bounds: cell(0, 1), action: .editCommand(.left)))
        keys.append(LayoutKey(label: "⌄", bounds: cell(1, 1), action: .editCommand(.down)))
        keys.append(LayoutKey(label: "›", bounds: cell(2, 1), action: .editCommand(.right)))
        keys.append(LayoutKey(label: "行尾", bounds: cell(3, 1), action: .editCommand(.lineEnd)))

        keys.append(LayoutKey(label: "复制", bounds: cell(0, 2), action: .editCommand(.copy)))
        keys.append(LayoutKey(label: "剪切", bounds: cell(1, 2), action: .editCommand(.cut)))
        keys.append(LayoutKey(label: "粘贴", bounds: cell(2, 2, cols: 2), action: .editCommand(.paste), accent: true))

        keys.append(LayoutKey(label: "返回键盘", bounds: cell(0, 3, cols: 2), action: .returnPanel, control: "fn_key"))
        keys.append(LayoutKey(label: "空格", bounds: cell(2, 3, cols: 2), action: .text(" "), gesture: .cursorAndSpaceVoice, control: "space_key"))
    }

    private func buildQuickPhrases(width: CGFloat, height: CGFloat, state: KeyboardUiState, gridOffset: CGFloat) {
        buildToolbar(width: width, state: state)
        let top = headerHeight
        let footerH = 44 * pt
        let listBottom = max(top, height - footerH)
        let viewport = CGRect(x: 0, y: top, width: width, height: listBottom - top)
        let phrases = state.settings.quickPhrases
        let itemH = 42 * pt
        gridLimit = max(0, CGFloat(phrases.count) * itemH - viewport.height)
        let clamped = min(max(gridOffset, 0), gridLimit)

        for (idx, phrase) in phrases.enumerated() {
            let y = top + CGFloat(idx) * itemH - clamped
            if y + itemH > top && y < listBottom {
                keys.append(LayoutKey(
                    label: phrase,
                    bounds: CGRect(x: 6 * pt, y: y + 2 * pt, width: width - 12 * pt, height: itemH - 4 * pt),
                    action: .text(phrase),
                    gesture: .gridScroll,
                    control: "phrase_item",
                    clip: viewport
                ))
            }
        }
        keys.append(LayoutKey(label: "返回键盘", bounds: CGRect(x: 6 * pt, y: listBottom + 3 * pt, width: width * 0.48 - 6 * pt, height: height - listBottom - 6 * pt), action: .returnPanel, control: "fn_key"))
        keys.append(LayoutKey(label: "管理短语…", bounds: CGRect(x: width * 0.52, y: listBottom + 3 * pt, width: width * 0.48 - 6 * pt, height: height - listBottom - 6 * pt), action: .openSettings, accent: true))
    }

    private func makeEnterKey(state: KeyboardUiState, bounds: CGRect, composingConfirm: Bool = false) -> LayoutKey {
        let label = (composingConfirm && state.composition.active) ? "确定" : state.enterLabel
        return LayoutKey(
            label: label,
            bounds: bounds,
            action: .enter,
            control: "return_key",
            accent: label != "换行"
        )
    }
}
