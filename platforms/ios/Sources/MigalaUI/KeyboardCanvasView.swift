import CoreGraphics
import Foundation
import MigalaCoreKit

/// Platform-neutral preedit syllable segmentation helper shared by UIKit CoreGraphics renderer and unit tests.
/// Matches Android `KeyboardView.updatePreeditDisplay` (`v1.2.2`).
public enum PreeditFormatter {
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let locked: Bool
        public let focused: Bool

        public init(text: String, locked: Bool, focused: Bool) {
            self.text = text
            self.locked = locked
            self.focused = focused
        }
    }

    public struct DisplayState: Equatable, Sendable {
        public let segments: [Segment]
        public let pendingInitialLabel: String

        public init(segments: [Segment], pendingInitialLabel: String = "") {
            self.segments = segments
            self.pendingInitialLabel = pendingInitialLabel
        }
    }

    public static func buildSegments(for state: KeyboardUiState, layout: KeyboardLayoutEngine = KeyboardLayoutEngine()) -> [Segment] {
        buildDisplay(for: state, layout: layout).segments
    }

    public static func buildDisplay(for state: KeyboardUiState, layout: KeyboardLayoutEngine = KeyboardLayoutEngine()) -> DisplayState {
        let comp = state.composition
        guard comp.active else {
            return DisplayState(segments: [], pendingInitialLabel: "")
        }
        let mode = state.settings.chineseMode
        if mode.isLetterShuangpin {
            let raw = Array(comp.preedit.filter { $0 != "'" })
            let readings = (comp.candidates.first?.pinyin ?? "").split(separator: " ").map(String.init)
            let segments = (0..<(raw.count / 2)).map { index in
                let locked = comp.locks[index]
                let reading = index < readings.count ? readings[index] : String(raw[index * 2...index * 2 + 1])
                return Segment(text: locked ?? reading, locked: locked != nil, focused: comp.focusSlot == index)
            }
            var pending = raw.count % 2 == 1 ? String(raw.suffix(1)) : ""
            if mode.isFourteen && !pending.isEmpty {
                pending = mode.groups.first { $0.first == raw.last } ?? pending
            }
            return DisplayState(segments: segments, pendingInitialLabel: pending)
        } else if mode == .t9Shuangpin {
            var pairs: [[Int]] = []
            var idx = 0
            while idx < comp.digits.count {
                let end = min(idx + 2, comp.digits.count)
                pairs.append(Array(comp.digits[idx..<end]))
                idx = end
            }
            let pending: Int? = (pairs.last?.count == 1) ? pairs.last?.first : nil
            let completed = (pending == nil) ? pairs : Array(pairs.dropLast())
            let bestReadingCand = comp.candidates.first(where: { $0.consumedSyllables >= completed.count && !completed.isEmpty })
                ?? comp.candidates.first
            let readings = (bestReadingCand?.pinyin ?? "").split(separator: " ").map(String.init)
            let segments: [Segment] = completed.enumerated().map { i, _ in
                let locked = comp.locks[i]
                let reading = (i < readings.count && !readings[i].isEmpty) ? readings[i] : nil
                let baseText = locked ?? reading ?? "…"
                let isFocused = (comp.focusSlot ?? 0) == i
                return Segment(text: baseText, locked: locked != nil, focused: isFocused)
            }
            let pendingLabel = pending.map { layout.initials(for: $0, state: state).joined(separator: "/") } ?? ""
            return DisplayState(segments: segments, pendingInitialLabel: pendingLabel)
        } else {
            let topReading = (comp.candidates.first?.pinyin ?? "")
                .split(separator: " ")
                .map(String.init)
                .filter { !$0.isEmpty }
            if !topReading.isEmpty && comp.canMix(in: mode) {
                let segments: [Segment] = topReading.enumerated().map { idx, syl in
                    let isLocked = comp.locks[idx] == syl
                    let focused = (comp.focusSlot ?? 0) == idx && topReading.count > 1
                    return Segment(text: syl, locked: isLocked, focused: focused)
                }
                return DisplayState(segments: segments, pendingInitialLabel: "")
            }
            let rawParts = comp.preedit
                .replacingOccurrences(of: "'", with: " ")
                .split(separator: " ")
                .map(String.init)
            if !rawParts.isEmpty {
                let focusedSlot = comp.focusSlot ?? 0
                let segments = rawParts.enumerated().map { idx, part in
                    let spelling = comp.locks[idx] ?? part
                    return Segment(
                        text: spelling,
                        locked: comp.locks[idx] != nil,
                        focused: idx == focusedSlot && rawParts.count > 1
                    )
                }
                return DisplayState(segments: segments, pendingInitialLabel: "")
            }
        if (mode == .qwertyQuanpin || mode.isFourteen) && !comp.preedit.isEmpty {
                return DisplayState(
                    segments: [Segment(text: comp.preedit, locked: false, focused: false)],
                    pendingInitialLabel: ""
                )
            }
            return DisplayState(segments: [], pendingInitialLabel: "")
        }
    }
}

#if canImport(UIKit) && os(iOS)
import UIKit

/// 1:1 visual & interaction counterpart to Android `KeyboardView.kt` (`v1.2.2`), rendered in pure CoreGraphics.
public final class KeyboardCanvasView: UIView {
    public var beginCursorDrag: (() -> ((Int) -> Bool)?)?
    public var onAction: ((KeyboardAction) -> Void)?
    public var onNextInputModeTouch: ((UIView, UIEvent) -> Void)?

    private lazy var layoutEngine = KeyboardLayoutEngine(
        expandedCandidateWidth: { [weak self] label, bold in
            self?.expandedCandidateWidth(label, bold: bold) ?? 0
        },
        expandedCandidateHeight: { [weak self] label, bold, width in
            self?.expandedCandidateHeight(label, bold: bold, width: width) ?? 0
        }
    )
    private var panel: String = MigalaPanels.chinese
    private var uiState = KeyboardUiState()
    private var theme = ImeThemeTokens.resolve(preset: .iosMinimal, darkMode: false)

    public private(set) var keys: [LayoutKey] = []
    private var modeMenu: [LayoutKey] = []
    private var lastSize = CGSize.zero
    private var expanded = false
    private var shiftState: KeyboardShiftState = .lower
    private var lastShiftTapTime: TimeInterval = 0
    private var symbolTab = 0
    private var sideOffset: CGFloat = 0
    private var stripOffset: CGFloat = 0
    private var gridOffset: CGFloat = 0
    private var preeditSegments: [PreeditFormatter.Segment] = []
    private var preeditSlotWidths: [CGFloat] = []
    private var pendingInitialLabel: String = ""

    private final class ActivePress {
        let session: Int64
        var blocked = false
        let touch: UITouch
        let key: LayoutKey
        let startPoint: CGPoint
        var lastPoint: CGPoint
        var dragged = false
        var consumed = false
        var moveCaret: ((Int) -> Bool)?
        let downTime: TimeInterval
        var caretMinX: CGFloat
        var caretMaxX: CGFloat
        var heldVoice = false
        var heldSpaceVoice = false
        var leftBounds = false
        var swipedUpSecondary = false
        var choices: [LayoutKey] = []
        var selected: LayoutKey?

        init(touch: UITouch, key: LayoutKey, point: CGPoint, session: Int64) {
            self.session = session
            self.touch = touch
            self.downTime = touch.timestamp
            self.caretMinX = point.x
            self.caretMaxX = point.x
            self.key = key
            self.startPoint = point
            self.lastPoint = point
        }
    }

    private var activePress: ActivePress?
    private var notice = ""
    private var clearNotice: DispatchWorkItem?

    private func showNotice(_ message: String) {
        clearNotice?.cancel()
        notice = message
        let item = DispatchWorkItem { [weak self] in
            self?.notice = ""
            self?.setNeedsDisplay()
        }
        clearNotice = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
        setNeedsDisplay()
    }
    private var backspaceTimer: Timer?
    private var voiceHoldWorkItem: DispatchWorkItem?
    private var spaceVoiceWorkItem: DispatchWorkItem?
    private var candidateLongPressItem: DispatchWorkItem?
    private var editHoldWorkItem: DispatchWorkItem?
    private var secondaryHoldWorkItem: DispatchWorkItem?

    public var toolbarMicFrame: CGRect? {
        keys.first(where: { $0.control == "toolbar_mic" })?.bounds
    }

    public var bootstrapButtonFrame: CGRect? {
        keys.first(where: { $0.control == "voice_panel_bootstrap" })?.bounds
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isOpaque = true
        contentMode = .redraw
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func update(panel: String, state: KeyboardUiState, darkMode: Bool) {
        let oldState = self.uiState
        if state.sessionId != oldState.sessionId { clearInteraction() }
        if state.noticeId != oldState.noticeId {
            if state.notice.isEmpty {
                clearNotice?.cancel()
                notice = ""
                setNeedsDisplay()
            } else {
                showNotice(state.notice)
            }
        }
        if let press = activePress, !press.choices.isEmpty {
            press.blocked = !state.decoding && !state.composition.canMix(in: state.settings.chineseMode)
            if press.blocked { press.selected = nil }
        }
        let previousPanel = self.panel
        let panelChanged = previousPanel != panel
        if panelChanged && panel == MigalaPanels.symbols {
            symbolTab = state.englishSymbols ? 1 : 0
        }
        if panelChanged || oldState.settings != state.settings || oldState.privateInput != state.privateInput
            || oldState.allowChinese != state.allowChinese || oldState.voiceStatus != state.voiceStatus {
            modeMenu = []
            if let press = activePress, !press.choices.isEmpty || press.key.control == "mode_choice"
                || panelChanged || oldState.privateInput != state.privateInput || oldState.settings.chineseMode != state.settings.chineseMode {
                cancelTimers()
                activePress = nil
            }
        }
        self.panel = panel
        self.uiState = state
        self.theme = ImeThemeTokens.resolve(preset: state.settings.themePreset, darkMode: darkMode)
        self.backgroundColor = UIColor(hexString: theme.background)

        if oldState.voiceStatus == state.voiceStatus
            && oldState.voiceSubtitle == state.voiceSubtitle
            && oldState.voiceRecording == state.voiceRecording
            && oldState.voiceError == state.voiceError
            && oldState.voiceNeedsBootstrap == state.voiceNeedsBootstrap
            && oldState.settings == state.settings
            && oldState.composition == state.composition
            && oldState.predictions == state.predictions
            && !panelChanged
            && oldState.voiceLevel != state.voiceLevel {
            setNeedsDisplay()
            return
        }

        if oldState.composition.candidates != state.composition.candidates || oldState.predictions != state.predictions {
            stripOffset = 0
            gridOffset = 0
        }
        let parityChanged = (oldState.composition.digits.count % 2) != (state.composition.digits.count % 2)
        if oldState.composition.pinyinChoices != state.composition.pinyinChoices
            || oldState.composition.active != state.composition.active
            || parityChanged {
            sideOffset = 0
        }
        let old = oldState.composition
        let next = state.composition
        let appended = next.digits.count > old.digits.count && next.digits.starts(with: old.digits)
        if expanded && MigalaPanels.isChinese(previousPanel) && (panelChanged || old.locks != next.locks
            || oldState.settings.chineseMode != state.settings.chineseMode || oldState.voiceStatus != state.voiceStatus
            || (!appended && (old.digits != next.digits || old.preedit != next.preedit))) {
            resetCandidateControls()
        }
        if state.composition.candidates.isEmpty {
            expanded = false
        }
        recomputePreeditMetrics()
        rebuildKeys()
        setNeedsDisplay()
    }

    func finishInputView() {
        clearInteraction()
        rebuildKeys()
        setNeedsDisplay()
    }

    private func clearInteraction() {
        clearNotice?.cancel()
        notice = ""
        modeMenu = []
        cancelTimers()
        activePress = nil
        resetCandidateControls()
    }

    private func resetCandidateControls() {
        expanded = false
        stripOffset = 0
        gridOffset = 0
        sideOffset = 0
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard lastSize != bounds.size else { return }
        let resized = lastSize.width > 0 && abs(lastSize.width - bounds.width) > 1
        lastSize = bounds.size
        modeMenu = []
        if let press = activePress, !press.choices.isEmpty || press.key.control == "mode_choice"
            || (resized && press.key.control == "tool_edit") {
            cancelTimers()
            activePress = nil
        }
        recomputePreeditMetrics()
        rebuildKeys()
        setNeedsDisplay()
    }

    private func recomputePreeditMetrics() {
        guard MigalaPanels.isChinese(panel) else {
            preeditSegments = []
            pendingInitialLabel = ""
            preeditSlotWidths = []
            return
        }
        let display = PreeditFormatter.buildDisplay(for: uiState, layout: layoutEngine)
        preeditSegments = display.segments
        pendingInitialLabel = display.pendingInitialLabel

        if preeditSegments.isEmpty {
            preeditSlotWidths = []
            return
        }
        let font = UIFont.systemFont(ofSize: 9.8 * theme.fontScale, weight: .bold)
        let pillPadX: CGFloat = 4.2
        preeditSlotWidths = preeditSegments.map { seg in
            let label = seg.locked ? "✓\(seg.text)" : seg.text
            let textW = (label as NSString).size(withAttributes: [.font: font]).width
            return max(22, textW + pillPadX * 2)
        }
    }

    private func rebuildKeys() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        lazy var candFont = UIFont.systemFont(ofSize: 17.5 * theme.fontScale, weight: .regular)
        keys = layoutEngine.build(
            panel: panel,
            width: bounds.width,
            height: bounds.height,
            state: uiState,
            expanded: expanded,
            shift: shiftState,
            symbolTab: symbolTab,
            sideOffset: sideOffset,
            stripOffset: stripOffset,
            gridOffset: gridOffset,
            preeditSlotWidths: preeditSlotWidths,
            candidateWidth: { word in
                (word as NSString).size(withAttributes: [.font: candFont]).width + 22
            }
        )
    }

    // MARK: - Palette (`KeyboardView.kt` 1:1 Surface Tokens)

    private struct Palette {
        let dark: Bool
        let background: UIColor
        let foreground: UIColor
        let accent: UIColor
        let headerSurface: UIColor
        let surface: UIColor
        let controlSurface: UIColor
        let hintSurface: UIColor
        let pressed: UIColor
        let selected: UIColor
        let accentPill: UIColor
        let shuangpinInk: UIColor
        let typoOrange: UIColor
        let returnSurface: UIColor
        let returnPressed: UIColor
        let muted: UIColor
        let voiceSurface: UIColor
        let voiceErrorSurface: UIColor
        let separator: UIColor
        let candidateDivider: UIColor
        let shadow: UIColor

        let finalAccent: UIColor

        init(theme: ImeThemeTokens, settings: KeyboardSettings) {
            let fg = UIColor(hexString: theme.foreground)
            var fr: CGFloat = 0, fgG: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
            fg.getRed(&fr, green: &fgG, blue: &fb, alpha: &fa)
            let isDark = fr > 0.5
            self.dark = isDark
            self.finalAccent = UIColor(hexString: settings.finalHighlight.color(preset: settings.themePreset, dark: isDark))
            self.background = UIColor(hexString: theme.background)
            self.foreground = fg
            let acc = UIColor(hexString: theme.accent)
            self.accent = acc

            let bgHex = theme.background.uppercased()
            let isIos = (bgHex == "#D1D4DB" || bgHex == "#1C1C1E")

            if isIos && isDark {
                self.headerSurface = UIColor(hexString: "#242426")
            } else if isIos && !isDark {
                self.headerSurface = UIColor(hexString: "#D5D8DF")
            } else if isDark {
                self.headerSurface = UIColor(hexString: "#202228")
            } else {
                self.headerSurface = UIColor(hexString: "#F5F7FB")
            }

            if isIos && isDark {
                self.surface = UIColor(hexString: "#48484A")
            } else if isDark {
                self.surface = UIColor(hexString: "#30333C")
            } else {
                self.surface = UIColor(hexString: "#FFFFFF")
            }

            if isIos && isDark {
                self.controlSurface = UIColor(hexString: "#2C2C2E")
            } else if isIos && !isDark {
                self.controlSurface = UIColor(hexString: "#AEB3BE")
            } else if isDark {
                self.controlSurface = UIColor(hexString: "#242730")
            } else {
                self.controlSurface = UIColor(hexString: "#D6DCE6")
            }

            if isIos && isDark {
                self.hintSurface = UIColor(hexString: "#262628")
            } else if isIos && !isDark {
                self.hintSurface = UIColor(hexString: "#C2C6D0")
            } else if isDark {
                self.hintSurface = UIColor(hexString: "#282B34")
            } else {
                self.hintSurface = UIColor(hexString: "#DCE2EB")
            }

            self.pressed = UIColor(hexString: isDark ? "#636366" : "#BCC1CC")
            self.selected = UIColor(hexString: isDark ? "#3A3A3C" : "#E2E6EE")
            self.accentPill = acc.withAlphaComponent(isDark ? (56.0 / 255.0) : (34.0 / 255.0))
            self.typoOrange = UIColor(hexString: isDark ? "#FBBF24" : "#D97706")
            self.returnSurface = acc

            var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
            acc.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
            self.returnPressed = UIColor(red: ar * 0.82, green: ag * 0.82, blue: ab * 0.82, alpha: 1.0)

            self.muted = UIColor(hexString: isDark ? "#98989F" : "#555962")
            self.shuangpinInk = UIColor(hexString: isDark ? "#E0E0E6" : "#424752")
            self.voiceSurface = UIColor(hexString: isDark ? "#FF453A" : "#FF3B30")
            self.voiceErrorSurface = UIColor(hexString: isDark ? "#6B4B24" : "#8A5B1C")
            self.separator = UIColor(hexString: isDark ? "#323236" : "#BEC3CE")
            self.candidateDivider = UIColor(hexString: isDark ? "#38383C" : "#C5CAD4")
            self.shadow = UIColor(hexString: theme.keyShadowColor)
        }
    }

    // MARK: - CoreGraphics Drawing (`KeyboardView.onDraw` 1:1 Parity)

    private var activeArea: CGRect {
        let side = uiState.settings.oneHanded
        let gap = side != .off && bounds.width >= 260 ? bounds.width * 0.18 : 0
        return CGRect(x: side == .right ? gap : 0, y: 0, width: bounds.width - gap, height: bounds.height)
    }

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let p = Palette(theme: theme, settings: uiState.settings)

        ctx.setFillColor(p.background.cgColor)
        ctx.fill(bounds)

        let activeLeft = activeArea.minX
        let activeRight = activeArea.maxX

        // Clean header strip (hidden during minimal voice mode for a unified clean canvas)
        if uiState.voiceStatus.isEmpty {
            ctx.setFillColor(p.headerSurface.cgColor)
            ctx.fill(CGRect(x: activeLeft, y: 0, width: activeRight - activeLeft, height: layoutEngine.headerHeight))
            ctx.setFillColor(p.separator.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: 0.6))
            ctx.fill(CGRect(x: activeLeft, y: layoutEngine.headerHeight - 0.6, width: activeRight - activeLeft, height: 0.6))
        } else {
            ctx.setFillColor(p.separator.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: 0.6))
        }

        // Compact 16pt top pinyin composition strip across both 9-key T9 and 26-key Chinese panels
        if MigalaPanels.isChinese(panel) && uiState.composition.active && uiState.voiceStatus.isEmpty {
            let start = keys.first { $0.control == "readings" }?.bounds.maxX ?? activeLeft
            drawPreeditBar(ctx: ctx, leftEdge: start, rightEdge: activeRight, p: p)
        }

        // Minimal centered floating voice capsule (`v1.2.2`)
        if !uiState.voiceStatus.isEmpty {
            drawVoicePanel(ctx: ctx, leftEdge: activeLeft, rightEdge: activeRight, p: p)
        }

        // Render all keys & vector icons
        for key in keys {
            drawKey(ctx: ctx, key: key, p: p)
        }

        if !modeMenu.isEmpty {
            drawOptions(modeMenu, selected: activePress?.key, p: p)
            return
        }
        if let press = activePress, !press.choices.isEmpty {
            if press.blocked { drawNotice("请先补全拼音或选词", top: press.choices[0].bounds.minY, p: p) }
            else { drawOptions(press.choices, selected: press.selected, p: p) }
            return
        }
        if !notice.isEmpty && activePress == nil { drawNotice(notice, top: 2, p: p) }

        // Key press & swipe-up preview bubble (46x46pt)
        if let cur = activePress {
            let showLetterPopup = !uiState.privateInput
                && (panel == MigalaPanels.english || panel == MigalaPanels.fullPinyin)
                && !cur.leftBounds && !cur.consumed && isPopupLetter(cur.key)
            let showSecondaryPopup = !uiState.privateInput && cur.swipedUpSecondary && cur.key.secondaryAction != nil
            if showLetterPopup || showSecondaryPopup {
                let popupText: String
                if cur.swipedUpSecondary, case .text(let val, _) = cur.key.secondaryAction {
                    popupText = val
                } else {
                    popupText = cur.swipedUpSecondary ? "。" : cur.key.label
                }
                let size: CGFloat = 46
                let maxLeft = max(2, bounds.width - size - 2)
                let left = min(max(cur.key.bounds.midX - size / 2, 2), maxLeft)
                let top = max(2, cur.key.bounds.minY - size + 4)
                let bubbleRect = CGRect(x: left, y: top, width: size, height: size)
                UIBezierPath(roundedRect: bubbleRect.offsetBy(dx: 0, dy: 1.5), cornerRadius: 8).fill(with: p.shadow)
                UIBezierPath(roundedRect: bubbleRect, cornerRadius: 8).fill(with: p.surface)
                drawLabel(
                    popupText,
                    in: bubbleRect,
                    size: 25,
                    color: cur.swipedUpSecondary ? p.accent : p.foreground,
                    bold: cur.swipedUpSecondary
                )
            }
        }
    }

    private var noticeBounds: CGRect {
        CGRect(x: activeArea.minX + 46, y: 1, width: max(0, activeArea.width - 88), height: 24)
    }

    private func drawNotice(_ message: String, top: CGFloat, p: Palette) {
        let width = min(202, activeArea.width - 6)
        let rect = activePress == nil ? noticeBounds : CGRect(x: activeArea.midX - width / 2, y: top, width: width, height: 34)
        UIBezierPath(roundedRect: rect, cornerRadius: 8).fill(with: p.foreground)
        drawLabel(message, in: rect, size: 13, color: p.surface, bold: true, shrink: true)
    }

    private func drawOptions(_ items: [LayoutKey], selected: LayoutKey?, p: Palette) {
        guard let first = items.first, let last = items.last else { return }
        let box = first.bounds.union(last.bounds)
        UIBezierPath(roundedRect: box.offsetBy(dx: 0, dy: 2), cornerRadius: 9).fill(with: p.shadow)
        UIBezierPath(roundedRect: box, cornerRadius: 9).fill(with: p.surface)
        for item in items {
            let rect = item.bounds
            let picked = item == selected || item.accent
            if picked {
                UIBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), cornerRadius: 7).fill(with: item.accent ? p.accentPill : p.pressed)
            }
            if item.control == "mode_choice" {
                let lines = item.label.components(separatedBy: "\n")
                let title = (item.accent ? "✓ " : "") + lines[0]
                let top = CGRect(x: rect.minX, y: rect.minY + 2, width: rect.width, height: rect.height / 2 - 2)
                let bottom = CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2 - 2)
                drawLabel(title, in: top, size: 11, color: item.accent ? p.accent : p.shuangpinInk, shrink: true)
                drawLabel(lines[1], in: bottom, size: 14, color: item.accent ? p.accent : p.foreground, bold: true, shrink: true)
            } else {
                drawLabel(item.label, in: rect, size: 20, color: picked ? p.accent : p.foreground, bold: picked, shrink: true)
            }
        }
    }

    private func drawWholeFinal(_ key: LayoutKey, in rect: CGRect, ctx: CGContext, p: Palette) {
        let grouped = key.control == "group_letter"
        let valid = !key.hint.isEmpty
        let value = valid ? key.hint : key.label
        let width = activeArea.width
        // One size and horizontal scale for the entire layout, independent of the onset.
        let size = grouped ? min(17, width / 22) : min(15, width / 26)
        let font = UIFont.systemFont(ofSize: min(size * theme.fontScale, rect.height * (grouped ? 0.31 : 0.46)), weight: .semibold)
        let accent = p.finalAccent
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: valid ? accent : p.muted]
        let fit = width / (grouped ? 6 : 10) - 7
        let scale = min(1, max(1, fit) / max(1, ("uang" as NSString).size(withAttributes: attributes).width))
        let wrap = valid && (value as NSString).size(withAttributes: attributes).width * scale > rect.width - 1
        let rows = wrap ? value.components(separatedBy: " ") : [value]
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: scale, y: 1)
        for (index, line) in rows.enumerated() {
            let extent = (line as NSString).size(withAttributes: attributes)
            let offset = (CGFloat(index) - CGFloat(rows.count - 1) / 2) * font.pointSize * 1.04
            (line as NSString).draw(at: CGPoint(x: -extent.width / 2, y: offset - extent.height / 2), withAttributes: attributes)
        }
        ctx.restoreGState()
    }

    private func drawFinals(_ line: String, key: LayoutKey, rect: CGRect, size: CGFloat, ctx: CGContext, p: Palette) {
        guard !line.isEmpty else { return }
        let font = UIFont.boldSystemFont(ofSize: size * theme.fontScale)
        let label = NSMutableAttributedString(string: line, attributes: [.font: font, .foregroundColor: p.shuangpinInk])
        let accent = p.finalAccent
        var offset = 0
        for part in line.components(separatedBy: " ") {
            let length = part.utf16.count
            if key.activeFinals.contains(part) {
                label.addAttribute(.foregroundColor, value: accent, range: NSRange(location: offset, length: length))
            }
            offset += length + 1
        }
        let extent = label.size()
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: min(1, max(0, rect.width - 2) / max(1, extent.width)), y: 1)
        label.draw(at: CGPoint(x: -extent.width / 2, y: -extent.height / 2))
        ctx.restoreGState()
    }

    private func drawPreeditBar(ctx: CGContext, leftEdge: CGFloat, rightEdge: CGFloat, p: Palette) {
        let labelRight = rightEdge - 8

        ctx.setFillColor(p.candidateDivider.cgColor)
        ctx.fill(CGRect(x: leftEdge + 8, y: layoutEngine.preeditHeight - 0.6, width: max(0, rightEdge - leftEdge - 16), height: 0.6))

        var x = leftEdge + 8
        let gap: CGFloat = 3
        let pillFont = UIFont.systemFont(ofSize: 9.8 * theme.fontScale, weight: .bold)

        for (idx, seg) in preeditSegments.enumerated() {
            if x >= labelRight { break }
            let pillW = idx < preeditSlotWidths.count ? preeditSlotWidths[idx] : 24
            let pillRight = min(x + pillW, labelRight)
            if pillRight - x < 12 { break }
            let pillRect = CGRect(x: x, y: 1.2, width: pillRight - x, height: layoutEngine.preeditHeight - 2.6)
            let fill: UIColor = seg.focused ? p.accentPill : (seg.locked ? p.selected : p.controlSurface)
            UIBezierPath(roundedRect: pillRect, cornerRadius: 4).fill(with: fill)
            let text = seg.locked ? "✓\(seg.text)" : seg.text
            let txtColor = (seg.locked || seg.focused) ? p.accent : p.foreground
            let size = (text as NSString).size(withAttributes: [.font: pillFont])
            let tx = max(pillRect.minX + 2.5, pillRect.midX - size.width / 2)
            let ty = pillRect.midY - size.height / 2
            (text as NSString).draw(at: CGPoint(x: tx, y: ty), withAttributes: [.font: pillFont, .foregroundColor: txtColor])
            x = pillRight + gap
        }

        if !pendingInitialLabel.isEmpty && x + 16 < labelRight {
            let measured = (pendingInitialLabel as NSString).size(withAttributes: [.font: pillFont]).width
            let pendingW = min(measured + 8, labelRight - x)
            let pendingRect = CGRect(x: x, y: 1.2, width: pendingW, height: layoutEngine.preeditHeight - 2.6)
            UIBezierPath(roundedRect: pendingRect, cornerRadius: 4).fill(with: p.accentPill)
            drawLabel(pendingInitialLabel, in: pendingRect, size: 9.4, color: p.accent, bold: true, shrink: true)
        }
    }

    private func drawVoicePanel(ctx: CGContext, leftEdge: CGFloat, rightEdge: CGFloat, p: Palette) {
        let availW = max(120, rightEdge - leftEdge)
        let btnH = min(66, bounds.height * 0.34)
        let btnTop = max(8, max(bounds.height - 14, btnH) - btnH)

        let hasLivePreview = !uiState.voiceSubtitle.isEmpty
        let maxCardW: CGFloat = (uiState.voiceError || uiState.voiceNeedsBootstrap || hasLivePreview) ? 292 : 216
        let cardW = min(min(max(availW - 40, 156), maxCardW), availW - 20)
        let cardH = min(hasLivePreview ? 88 : 76, max(48, btnTop - 14))
        let cx = (leftEdge + rightEdge) / 2.0
        let cy = btnTop * 0.52
        let cardRect = CGRect(x: cx - cardW / 2.0, y: cy - cardH / 2.0, width: cardW, height: cardH)

        UIBezierPath(roundedRect: cardRect.offsetBy(dx: 0, dy: 1.0), cornerRadius: 18).fill(with: p.shadow)
        UIBezierPath(roundedRect: cardRect, cornerRadius: 18).fill(with: p.surface)

        let waveCy = cardRect.minY + cardH * (hasLivePreview ? 0.30 : 0.38)
        if uiState.voiceRecording {
            let norm = min(max(CGFloat(uiState.voiceLevel) / 9000.0, 0.08), 1.0)
            let weights: [CGFloat] = [0.32, 0.54, 0.78, 0.96, 1.0, 0.94, 0.76, 0.52, 0.30]
            let barW: CGFloat = 3.2
            let step: CGFloat = 7.2
            let startX = cx - CGFloat(weights.count - 1) * step / 2.0
            for (i, w) in weights.enumerated() {
                let x = startX + CGFloat(i) * step
                let halfH = 2.8 + 10.5 * norm * w
                let barRect = CGRect(x: x - barW / 2.0, y: waveCy - halfH, width: barW, height: halfH * 2.0)
                UIBezierPath(roundedRect: barRect, cornerRadius: 1.6).fill(with: p.voiceSurface)
            }
        } else {
            let circleColor = uiState.voiceError ? p.voiceErrorSurface.withAlphaComponent(36.0 / 255.0) : p.accentPill
            UIBezierPath(ovalIn: CGRect(x: cx - 13, y: waveCy - 13, width: 26, height: 26)).fill(with: circleColor)
            drawMicrophone(ctx: ctx, bounds: CGRect(x: cx - 9, y: waveCy - 9, width: 18, height: 18), scale: 0.72, color: p.muted)
        }

        let conciseStatus: String
        if uiState.voiceError {
            conciseStatus = uiState.voiceStatus
        } else if uiState.voiceStatus.contains("松开") {
            conciseStatus = "正在录音 · 松开上屏"
        } else if uiState.voiceRecording {
            conciseStatus = "正在录音…"
        } else {
            conciseStatus = uiState.voiceStatus
        }
        if hasLivePreview {
            let statusRect = CGRect(x: cardRect.minX + 12, y: cardRect.minY + cardH * 0.50, width: cardW - 24, height: 18)
            let subRect = CGRect(x: cardRect.minX + 12, y: cardRect.minY + cardH * 0.71, width: cardW - 24, height: 18)
            let titleColor = uiState.voiceError ? p.voiceErrorSurface : p.foreground
            drawLabel(conciseStatus, in: statusRect, size: 12.5, color: titleColor, bold: true, shrink: true)
            drawLabel(uiState.voiceSubtitle, in: subRect, size: 11.5, color: p.muted, bold: false, shrink: true)
        } else {
            let statusRect = CGRect(
                x: cardRect.minX + 12,
                y: cardRect.minY + cardH * 0.60,
                width: cardW - 24,
                height: max(16, cardRect.maxY - 6 - (cardRect.minY + cardH * 0.60))
            )
            let titleColor = uiState.voiceError ? p.voiceErrorSurface : p.foreground
            drawLabel(conciseStatus, in: statusRect, size: 13.5, color: titleColor, bold: true, shrink: true)
        }
    }

    private func drawKey(ctx: CGContext, key: LayoutKey, p: Palette) {
        if key.control == "readings" {
            drawLabel(key.label, in: key.bounds, size: 10, color: p.accent, bold: true, shrink: true)
            return
        }
        guard key.control != "candidate_grid_background" else { return }
        var visualBounds = key.bounds
        // Keep full 0..50pt touch bounds for Chinese header candidates & expand button, while shifting
        // their visual box below the 14pt compact pinyin strip (`14..50pt` = `36pt` clean visual box)
        if MigalaPanels.isChinese(panel) && uiState.composition.active && uiState.voiceStatus.isEmpty
            && visualBounds.minY == 0 && visualBounds.maxY == layoutEngine.headerHeight
            && (key.gesture == .stripScroll || key.control == "expand" || key.action == .clear) {
            visualBounds.origin.y = layoutEngine.preeditHeight
            visualBounds.size.height = max(0, layoutEngine.headerHeight - layoutEngine.preeditHeight)
        }
        var keyRect = visualBounds
        let down = activePress.map {
            !$0.leftBounds && $0.key.bounds == key.bounds && $0.key.action == key.action && $0.key.control == key.control
        } ?? false

        if key.control == "one_handed_expand" {
            let circleRect = CGRect(x: keyRect.midX - 18, y: keyRect.midY - 18, width: 36, height: 36)
            UIBezierPath(ovalIn: circleRect).fill(with: down ? p.pressed : p.controlSurface)
            drawOneHandedExpandIcon(
                ctx: ctx,
                cx: keyRect.midX,
                cy: keyRect.midY,
                leftDock: uiState.settings.oneHanded == .left,
                color: p.foreground
            )
            return
        }

        if key.control == "voice_panel_primary"
            || key.control == "voice_panel_bootstrap"
            || key.control == "voice_panel_cancel"
            || key.control == "voice_panel_back" {
            let inset = keyRect.insetBy(dx: 3, dy: 3)
            let r: CGFloat = 15
            UIBezierPath(roundedRect: inset.offsetBy(dx: 0, dy: 1.2), cornerRadius: r).fill(with: p.shadow)
            if key.control == "voice_panel_primary" || key.control == "voice_panel_bootstrap" {
                let base = uiState.voiceRecording ? p.voiceSurface : p.returnSurface
                UIBezierPath(roundedRect: inset, cornerRadius: r).fill(with: down ? p.returnPressed : base)
                let primaryText: String
                if key.control == "voice_panel_bootstrap" {
                    primaryText = "一键激活"
                } else if uiState.voiceRecording {
                    primaryText = "■  说完了"
                } else if uiState.voiceError {
                    primaryText = "重新开始"
                } else if uiState.voiceStatus.contains("识别") {
                    primaryText = "正在识别…"
                } else {
                    primaryText = "说完了"
                }
                drawLabel(primaryText, in: inset, size: 17, color: .white, bold: true, shrink: true)
            } else {
                UIBezierPath(roundedRect: inset, cornerRadius: r).fill(with: down ? p.pressed : p.controlSurface)
                drawLabel(key.label, in: inset, size: 16, color: p.foreground, bold: true, shrink: true)
            }
            return
        }

        let isSwitchAction: Bool
        if case .switchPanel = key.action { isSwitchAction = true } else { isSwitchAction = false }
        let isSelectCandidate: Bool
        if case .select = key.action { isSelectCandidate = true } else { isSelectCandidate = false }
        let isSelectPrediction: Bool
        if case .selectPrediction = key.action { isSelectPrediction = true } else { isSelectPrediction = false }

        let functionKey = key.gesture == .sideScroll
            || key.action == .backspace
            || key.action == .clear
            || key.action == .voice
            || key.action == .returnPanel
            || isSwitchAction
            || key.action == .pinyin("'")
            || key.control == "shift"
            || key.control.hasPrefix("tab")
        let primaryReturn = (key.action == .enter && key.label != "换行")

        ctx.saveGState()
        if let clip = key.clip {
            ctx.clip(to: clip)
        }

        if !key.plain {
            let insetX: CGFloat = (key.control == "phrase_item") ? 2.0 : 2.6
            let insetY: CGFloat = (key.control == "phrase_item") ? 2.0 : 3.2
            keyRect = keyRect.insetBy(dx: insetX, dy: insetY)
            let radius = theme.keyCornerRadiusPt
            UIBezierPath(roundedRect: keyRect.offsetBy(dx: 0, dy: theme.keyShadowAlpha), cornerRadius: radius).fill(with: p.shadow)

            let fill: UIColor
            if key.action == .voice && uiState.voiceRecording {
                fill = p.voiceSurface
            } else if primaryReturn {
                fill = down ? p.returnPressed : p.returnSurface
            } else if down {
                fill = p.pressed
            } else if key.gesture == .sideScroll && key.accent {
                fill = p.accentPill
            } else if key.showingFinals && key.hint.isEmpty {
                fill = UIColor(hexString: p.dark ? "#333740" : "#e3e6eb")
            } else if key.mutedText {
                fill = p.hintSurface
            } else if key.accent && functionKey {
                fill = p.surface
            } else if functionKey || key.action == .enter {
                fill = p.controlSurface
            } else {
                fill = p.surface
            }
            UIBezierPath(roundedRect: keyRect, cornerRadius: radius).fill(with: fill)
        } else {
            if key.control == "clipboard_paste" {
                let pillRect = CGRect(x: keyRect.minX, y: keyRect.minY, width: keyRect.width + 22, height: keyRect.height)
                UIBezierPath(roundedRect: pillRect, cornerRadius: 13).fill(with: down ? p.pressed : p.surface)
            } else if down || key.accent {
                let vInset: CGFloat = keyRect.height >= 40 ? 7 : 3
                let pillRect = keyRect.insetBy(dx: 3, dy: vInset)
                let fill: UIColor
                if down {
                    fill = p.pressed
                } else if isSelectCandidate || isSelectPrediction || key.control == "tool_one_handed" {
                    fill = p.accentPill
                } else {
                    fill = p.selected
                }
                UIBezierPath(roundedRect: pillRect, cornerRadius: 7).fill(with: fill)
                keyRect = pillRect
            }

            if key.gesture == .stripScroll && !key.accent && !down {
                ctx.setFillColor(p.candidateDivider.cgColor)
                ctx.fill(CGRect(x: visualBounds.maxX - 0.7, y: visualBounds.midY - 6.5, width: 0.7, height: 13))
            }
            if key.control == "expand" || key.control == "clear_predictions" {
                ctx.setFillColor(p.candidateDivider.cgColor)
                ctx.fill(CGRect(x: visualBounds.minX, y: visualBounds.midY - 8, width: 0.7, height: 16))
            }
        }

        // Warm orange underline on typo-rescued candidates (e.g. `gaun` -> `馆`)
        if key.typoHighlight && isSelectCandidate {
            let underRect = CGRect(x: keyRect.minX + 10, y: keyRect.maxY - 2.2, width: max(4, keyRect.width - 20), height: 1.6)
            UIBezierPath(roundedRect: underRect, cornerRadius: 1).fill(with: p.typoOrange)
        }

        let textColor: UIColor
        if primaryReturn {
            textColor = .white
        } else if key.plain && !uiState.voiceStatus.isEmpty {
            textColor = .white
        } else if key.mutedText {
            textColor = p.muted
        } else if key.gesture == .sideScroll && key.accent {
            textColor = p.accent
        } else if key.plain && key.accent && (isSelectCandidate || isSelectPrediction || key.control == "clipboard_paste") {
            textColor = p.accent
        } else {
            textColor = p.foreground
        }

        if key.showingFinals {
            drawWholeFinal(key, in: keyRect, ctx: ctx, p: p)
        } else if key.control == "group_letter" {
            let show = uiState.settings.chineseMode.isShuangpin14 && uiState.settings.shuangpinHints
            let hintHeight: CGFloat = show ? min(17, keyRect.height * 0.37) : 0
            let letterHeight = keyRect.height - hintHeight
            let cell = keyRect.width / CGFloat(key.label.count)
            let inset: CGFloat = show ? 7 : 0
            let fontSize = min(17, (letterHeight - inset) * 0.95, activeArea.width / 14 - 3)
            for (index, letter) in key.label.enumerated() {
                let left = keyRect.minX + CGFloat(index) * cell
                let box = CGRect(x: left - 1.5, y: keyRect.minY + inset, width: cell + 3, height: letterHeight - inset)
                drawLabel(String(letter), in: box, size: fontSize, color: p.foreground, main: true, shrink: true)
            }
            let band = CGRect(x: keyRect.minX, y: keyRect.maxY - hintHeight, width: keyRect.width, height: hintHeight)
            drawFinals(key.hint, key: key, rect: band, size: min(12, hintHeight * 0.85), ctx: ctx, p: p)
        } else if key.control == "sp_letter" {
            let height = min(keyRect.height * 0.26, 12)
            let size = min(10, height * 0.87)
            let stacked = key.cornerHint.isEmpty && key.hint.count > 4 && key.hint.contains(" ")
            let lines = stacked ? key.hint.split(separator: " ", maxSplits: 1).map(String.init) : [key.hint]
            let top = CGRect(x: keyRect.minX, y: keyRect.minY, width: keyRect.width, height: height)
            if lines.count == 2 { drawFinals(lines[0], key: key, rect: top, size: size, ctx: ctx, p: p) }
            let center = keyRect.insetBy(dx: -2, dy: height)
            drawLabel(key.label, in: center, size: min(17, center.height * 0.9), color: p.foreground, main: true, shrink: true)
            let bottom = top.offsetBy(dx: 0, dy: keyRect.height - height)
            drawFinals(lines.last ?? "", key: key, rect: bottom, size: size, ctx: ctx, p: p)
        } else if key.hint.isEmpty {
            if key.action == .voice {
                if uiState.voiceRecording && (!key.plain || !uiState.voiceStatus.isEmpty) {
                    let sq = CGRect(x: keyRect.midX - 5.5, y: keyRect.midY - 5.5, width: 11, height: 11)
                    UIBezierPath(roundedRect: sq, cornerRadius: 2).fill(with: .white)
                } else {
                    let scale: CGFloat = key.plain ? 0.82 : 1.0
                    drawMicrophone(ctx: ctx, bounds: keyRect, scale: scale, color: scale < 1.0 ? p.muted : p.foreground)
                }
            } else if key.control == "mode_icon" {
                drawInputModeIcon(ctx: ctx, bounds: key.bounds, color: down ? p.accent : p.muted)
            } else if key.control == "tool_phrases" {
                drawPhrasesIcon(ctx: ctx, bounds: key.bounds, color: down ? p.accent : p.muted)
            } else if key.control == "tool_edit" {
                drawEditCursorIcon(ctx: ctx, bounds: key.bounds, color: down ? p.accent : p.muted)
            } else if key.control == "tool_one_handed" {
                drawOneHandedToolbarIcon(
                    ctx: ctx,
                    bounds: key.bounds,
                    mode: uiState.settings.oneHanded,
                    color: (key.accent || down) ? p.accent : p.muted
                )
            } else if key.plain && key.action == .dismissKeyboard {
                drawDismissKeyboardIcon(ctx: ctx, bounds: key.bounds, color: down ? p.accent : p.muted)
            } else if key.control == "globe_switch" {
                drawGlobeIcon(ctx: ctx, bounds: key.bounds, color: down ? p.accent : p.muted)
            } else if key.plain && key.control == "expand" {
                drawChevronIcon(ctx: ctx, bounds: visualBounds, up: expanded, color: down ? p.accent : p.muted)
            } else if key.action == .backspace {
                drawBackspaceIcon(ctx: ctx, bounds: keyRect, color: p.foreground)
            } else {
                let displayLabel: String
                if key.gesture == .sideScroll && key.accent {
                    displayLabel = "✓ \(key.label)"
                } else {
                    displayLabel = key.label
                }

                let fontSize: CGFloat
                if key.control == "clipboard_paste" {
                    fontSize = 12
                } else if key.control == "clipboard_dismiss" || key.control == "clear_predictions" {
                    fontSize = 14
                } else if key.control == "phrase_item" {
                    fontSize = 14.5
                } else if key.gesture == .sideScroll {
                    fontSize = key.mutedText ? 13.5 : 14.5
                } else if key.plain && (isSelectCandidate || isSelectPrediction) && key.bounds.height >= 40 {
                    fontSize = 18
                } else if key.plain && (isSelectCandidate || isSelectPrediction) {
                    fontSize = 17.5
                } else if key.plain {
                    fontSize = 16.5
                } else if key.action == .enter {
                    fontSize = 16
                } else if key.action == .clear || isSwitchAction || key.action == .returnPanel || key.action == .pinyin("'") {
                    fontSize = 14
                } else if key.control.hasPrefix("tab") {
                    fontSize = 14
                } else if (panel == MigalaPanels.english || panel == MigalaPanels.fullPinyin) && isPopupLetter(key) {
                    fontSize = 21.5
                } else {
                    fontSize = 18
                }

                let isMain: Bool
                if case .digit = key.action { isMain = true }
                else { isMain = (panel == MigalaPanels.english || panel == MigalaPanels.fullPinyin) && isPopupLetter(key) }
                let isBold = key.action == .enter
                    || (key.plain && key.accent)
                    || (key.gesture == .sideScroll && !key.mutedText)
                let fitUtility: Bool
                switch key.action {
                case .utility(.clear, _, _), .utility(.split, _, _): fitUtility = true
                default: fitUtility = false
                }
                let canShrink = fitUtility || key.action == .enter
                    || key.action == .clear
                    || key.control.hasPrefix("tab")
                    || key.gesture == .sideScroll
                    || isSwitchAction
                    || key.action == .pinyin("'")
                let centered = key.control != "phrase_item" && key.control != "clipboard_paste"

                if key.gesture == .gridScroll && isSelectCandidate {
                    drawExpandedCandidate(displayLabel, in: keyRect, color: textColor, bold: isBold)
                } else {
                    drawLabel(
                        displayLabel,
                        in: keyRect,
                        size: fontSize,
                        color: textColor,
                        centered: centered,
                        bold: isBold,
                        main: isMain, shrink: canShrink || isMain, fitUtility: fitUtility
                    )
                }
            }
        } else {
            let split = keyRect.midY + 4
            let headingTop = key.cornerHint.isEmpty ? keyRect.minY : (keyRect.minY + 7)
            let topBox = CGRect(x: keyRect.minX, y: headingTop, width: keyRect.width, height: max(10, split - headingTop))
            let botBox = CGRect(x: keyRect.minX, y: split, width: keyRect.width, height: max(8, keyRect.maxY - split))
            let digit: Bool
            if case .digit = key.action { digit = true } else { digit = false }
            drawLabel(key.label, in: topBox, size: 18, color: textColor, main: digit, shrink: true)
            drawLabel(key.hint, in: botBox, size: 9.8, color: p.muted, shrink: true)
        }

        if (key.control == "group_letter" || key.control == "sp_letter") && !key.cornerHint.isEmpty {
            let size = min(7, keyRect.height * 0.20)
            (key.cornerHint as NSString).draw(at: CGPoint(x: keyRect.minX + 1.5, y: keyRect.minY + 1),
                                             withAttributes: [.font: UIFont.boldSystemFont(ofSize: size), .foregroundColor: p.shuangpinInk])
        } else if !key.cornerHint.isEmpty {
            let cFont = UIFont.systemFont(ofSize: 9.5 * theme.fontScale, weight: .regular)
            let cSize = (key.cornerHint as NSString).size(withAttributes: [.font: cFont])
            let pt = CGPoint(x: keyRect.maxX - cSize.width - 4.5, y: keyRect.minY + 1.8)
            (key.cornerHint as NSString).draw(at: pt, withAttributes: [.font: cFont, .foregroundColor: p.muted])
        }

        ctx.restoreGState()
    }

    // MARK: - 1:1 Vector Icon Suite (`KeyboardView.kt` lines 790–997)

    private func configureStroke(_ ctx: CGContext, color: UIColor, width: CGFloat) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
    }

    private func drawInputModeIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let frame = CGRect(x: cx - 8.5, y: cy - 6, width: 17, height: 12)
        let outline = UIBezierPath(roundedRect: frame, cornerRadius: 2.4)
        color.setStroke()
        outline.lineWidth = 1.5
        outline.stroke()
        ctx.setFillColor(color.cgColor)
        let dotR: CGFloat = 0.9
        for i in -2...2 {
            let x = cx + CGFloat(i) * 2.8
            let y = cy - 2.6
            ctx.fillEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
        }
        for i in -1...1 {
            let x = cx + CGFloat(i) * 3.0
            let y = cy + 0.1
            ctx.fillEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2))
        }
        configureStroke(ctx, color: color, width: 1.5)
        ctx.move(to: CGPoint(x: cx - 3.8, y: cy + 3.1))
        ctx.addLine(to: CGPoint(x: cx + 3.8, y: cy + 3.1))
        ctx.strokePath()
    }

    private func drawPhrasesIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let bubble = CGRect(x: cx - 7, y: cy - 6, width: 14, height: 10)
        let path = UIBezierPath(roundedRect: bubble, cornerRadius: 3)
        color.setStroke()
        path.lineWidth = 1.5
        path.stroke()

        configureStroke(ctx, color: color, width: 1.5)
        ctx.move(to: CGPoint(x: cx - 3.8, y: cy - 2.2))
        ctx.addLine(to: CGPoint(x: cx + 3.8, y: cy - 2.2))
        ctx.move(to: CGPoint(x: cx - 3.8, y: cy + 0.8))
        ctx.addLine(to: CGPoint(x: cx + 1.5, y: cy + 0.8))
        ctx.move(to: CGPoint(x: cx - 2.5, y: cy + 4))
        ctx.addLine(to: CGPoint(x: cx - 4.5, y: cy + 7))
        ctx.addLine(to: CGPoint(x: cx + 0.5, y: cy + 4))
        ctx.strokePath()
    }

    private func drawEditCursorIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        configureStroke(ctx, color: color, width: 1.55)
        ctx.move(to: CGPoint(x: cx, y: cy - 6.5))
        ctx.addLine(to: CGPoint(x: cx, y: cy + 6.5))
        ctx.move(to: CGPoint(x: cx - 2.4, y: cy - 6.5))
        ctx.addLine(to: CGPoint(x: cx + 2.4, y: cy - 6.5))
        ctx.move(to: CGPoint(x: cx - 2.4, y: cy + 6.5))
        ctx.addLine(to: CGPoint(x: cx + 2.4, y: cy + 6.5))
        ctx.move(to: CGPoint(x: cx - 4.5, y: cy - 3))
        ctx.addLine(to: CGPoint(x: cx - 7.5, y: cy))
        ctx.addLine(to: CGPoint(x: cx - 4.5, y: cy + 3))
        ctx.move(to: CGPoint(x: cx + 4.5, y: cy - 3))
        ctx.addLine(to: CGPoint(x: cx + 7.5, y: cy))
        ctx.addLine(to: CGPoint(x: cx + 4.5, y: cy + 3))
        ctx.strokePath()
    }

    private func drawOneHandedToolbarIcon(ctx: CGContext, bounds: CGRect, mode: OneHandedMode, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let outer = UIBezierPath(roundedRect: CGRect(x: cx - 7, y: cy - 5.5, width: 14, height: 11), cornerRadius: 2)
        color.setStroke()
        outer.lineWidth = 1.5
        outer.stroke()

        let shaded = color.withAlphaComponent(90.0 / 255.0)
        switch mode {
        case .left:
            UIBezierPath(roundedRect: CGRect(x: cx - 5.5, y: cy - 4, width: 7, height: 8), cornerRadius: 1.2).fill(with: shaded)
        case .right:
            UIBezierPath(roundedRect: CGRect(x: cx - 1.5, y: cy - 4, width: 7, height: 8), cornerRadius: 1.2).fill(with: shaded)
        case .off:
            configureStroke(ctx, color: color, width: 1.5)
            ctx.move(to: CGPoint(x: cx - 2.2, y: cy - 5.5))
            ctx.addLine(to: CGPoint(x: cx - 2.2, y: cy + 5.5))
            ctx.strokePath()
        }
    }

    private func drawOneHandedExpandIcon(ctx: CGContext, cx: CGFloat, cy: CGFloat, leftDock: Bool, color: UIColor) {
        configureStroke(ctx, color: color, width: 1.8)
        let dir: CGFloat = leftDock ? 1 : -1
        ctx.move(to: CGPoint(x: cx - 2.5 * dir, y: cy - 5))
        ctx.addLine(to: CGPoint(x: cx + 2.5 * dir, y: cy))
        ctx.addLine(to: CGPoint(x: cx - 2.5 * dir, y: cy + 5))
        ctx.strokePath()
    }

    private func drawMicrophone(ctx: CGContext, bounds: CGRect, scale: CGFloat = 1.0, color: UIColor) {
        let x = bounds.midX
        let y = bounds.midY
        let capsule = CGRect(x: x - 3.2 * scale, y: y - 9 * scale, width: 6.4 * scale, height: 10 * scale)
        let capPath = UIBezierPath(roundedRect: capsule, cornerRadius: 3.2 * scale)
        color.setStroke()
        capPath.lineWidth = 1.6
        capPath.stroke()

        let arcPath = UIBezierPath(
            arcCenter: CGPoint(x: x, y: y + 1 * scale),
            radius: 6 * scale,
            startAngle: 0,
            endAngle: .pi,
            clockwise: true
        )
        arcPath.lineWidth = 1.6
        arcPath.lineCapStyle = .round
        arcPath.stroke()

        configureStroke(ctx, color: color, width: 1.6)
        ctx.move(to: CGPoint(x: x, y: y + 7 * scale))
        ctx.addLine(to: CGPoint(x: x, y: y + 10 * scale))
        ctx.move(to: CGPoint(x: x - 3 * scale, y: y + 10 * scale))
        ctx.addLine(to: CGPoint(x: x + 3 * scale, y: y + 10 * scale))
        ctx.strokePath()
    }

    private func drawDismissKeyboardIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let kbRect = CGRect(x: cx - 7, y: cy - 6, width: 14, height: 7.2)
        let path = UIBezierPath(roundedRect: kbRect, cornerRadius: 2)
        color.setStroke()
        path.lineWidth = 1.55
        path.stroke()

        configureStroke(ctx, color: color, width: 1.55)
        ctx.move(to: CGPoint(x: cx - 3.2, y: cy - 1.2))
        ctx.addLine(to: CGPoint(x: cx + 3.2, y: cy - 1.2))
        ctx.move(to: CGPoint(x: cx - 3.2, y: cy + 4.4))
        ctx.addLine(to: CGPoint(x: cx, y: cy + 7.2))
        ctx.addLine(to: CGPoint(x: cx + 3.2, y: cy + 4.4))
        ctx.strokePath()
    }

    private func drawGlobeIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let r: CGFloat = 7.2
        configureStroke(ctx, color: color, width: 1.45)
        ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        ctx.strokeEllipse(in: CGRect(x: cx - 3.3, y: cy - r, width: 6.6, height: r * 2))
        ctx.move(to: CGPoint(x: cx - r, y: cy))
        ctx.addLine(to: CGPoint(x: cx + r, y: cy))
        ctx.strokePath()
    }

    private func drawChevronIcon(ctx: CGContext, bounds: CGRect, up: Bool, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let dx: CGFloat = 4.6
        let dy: CGFloat = 2.5
        configureStroke(ctx, color: color, width: 1.7)
        if up {
            ctx.move(to: CGPoint(x: cx - dx, y: cy + dy))
            ctx.addLine(to: CGPoint(x: cx, y: cy - dy))
            ctx.addLine(to: CGPoint(x: cx + dx, y: cy + dy))
        } else {
            ctx.move(to: CGPoint(x: cx - dx, y: cy - dy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + dy))
            ctx.addLine(to: CGPoint(x: cx + dx, y: cy - dy))
        }
        ctx.strokePath()
    }

    private func drawBackspaceIcon(ctx: CGContext, bounds: CGRect, color: UIColor) {
        let cx = bounds.midX
        let cy = bounds.midY
        let left = cx - 9.2
        let tip = cx - 4.2
        let right = cx + 8.8
        let halfH: CGFloat = 6.0

        let poly = UIBezierPath()
        poly.move(to: CGPoint(x: left, y: cy))
        poly.addLine(to: CGPoint(x: tip, y: cy - halfH))
        poly.addLine(to: CGPoint(x: right, y: cy - halfH))
        poly.addLine(to: CGPoint(x: right, y: cy + halfH))
        poly.addLine(to: CGPoint(x: tip, y: cy + halfH))
        poly.close()
        color.setStroke()
        poly.lineWidth = 1.6
        poly.lineJoinStyle = .round
        poly.stroke()

        let xCenter = cx + 2.0
        let xHalf: CGFloat = 2.5
        configureStroke(ctx, color: color, width: 1.6)
        ctx.move(to: CGPoint(x: xCenter - xHalf, y: cy - xHalf))
        ctx.addLine(to: CGPoint(x: xCenter + xHalf, y: cy + xHalf))
        ctx.move(to: CGPoint(x: xCenter + xHalf, y: cy - xHalf))
        ctx.addLine(to: CGPoint(x: xCenter - xHalf, y: cy + xHalf))
        ctx.strokePath()
    }

    // MARK: - Typography Helper (`KeyboardView.drawLabel` Parity)

    private func expandedCandidateAttributes(bold: Bool, color: UIColor = .black) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.alignment = .center
        return [
            .font: expandedCandidateFont(bold: bold),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }

    private func expandedCandidateFont(bold: Bool) -> UIFont {
        UIFont.systemFont(ofSize: 18 * theme.fontScale, weight: bold ? .bold : .regular)
    }

    private func expandedCandidateWidth(_ label: String, bold: Bool) -> CGFloat {
        ceil((label as NSString).size(withAttributes: [.font: expandedCandidateFont(bold: bold)]).width) + 12
    }

    private func expandedCandidateHeight(_ label: String, bold: Bool, width: CGFloat) -> CGFloat {
        let rect = (label as NSString).boundingRect(
            with: CGSize(width: max(1, width - 12), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: expandedCandidateAttributes(bold: bold),
            context: nil
        )
        return ceil(rect.height) + 12
    }

    private func drawExpandedCandidate(_ label: String, in bounds: CGRect, color: UIColor, bold: Bool) {
        let height = expandedCandidateHeight(label, bold: bold, width: bounds.width) - 12
        let rect = CGRect(x: bounds.minX + 6, y: bounds.midY - height / 2, width: max(1, bounds.width - 12), height: height)
        (label as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: expandedCandidateAttributes(bold: bold, color: color),
            context: nil
        )
    }

    private func drawLabel(
        _ label: String,
        in bounds: CGRect,
        size: CGFloat,
        color: UIColor,
        centered: Bool = true,
        bold: Bool = false,
        main: Bool = false,
        shrink: Bool = false,
        fitUtility: Bool = false
    ) {
        guard !label.isEmpty, bounds.width > 2, bounds.height > 2 else { return }
        let pad: CGFloat = centered ? 6 : 12
        let availWidth = max(0, bounds.width - pad)
        let weight: UIFont.Weight = main ? .semibold : bold ? .bold : .regular
        var font = UIFont.systemFont(ofSize: size * theme.fontScale, weight: weight)
        var measured = (label as NSString).size(withAttributes: [.font: font])

        if shrink && measured.width > availWidth && measured.width > 0 {
            // Leave room for rounding when the fallback CJK face is remeasured.
            let factor = fitUtility ? max(1, availWidth - 0.25) / measured.width : max(0.58, availWidth / measured.width)
            font = UIFont.systemFont(ofSize: size * theme.fontScale * factor, weight: weight)
            measured = (label as NSString).size(withAttributes: [.font: font])
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = shrink ? .byClipping : .byTruncatingTail
        paragraph.alignment = centered ? .center : .left

        let drawRect: CGRect
        if centered {
            let w = min(measured.width + 2, bounds.width)
            drawRect = CGRect(
                x: bounds.midX - w / 2.0,
                y: bounds.midY - measured.height / 2.0,
                width: w,
                height: measured.height
            )
        } else {
            drawRect = CGRect(
                x: bounds.minX + 8,
                y: bounds.midY - measured.height / 2.0,
                width: max(0, bounds.width - 12),
                height: measured.height
            )
        }
        (label as NSString).draw(in: drawRect, withAttributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    private func isPopupLetter(_ key: LayoutKey) -> Bool {
        guard !key.plain, key.control.isEmpty || key.control == "sp_letter", key.label.count == 1, let ch = key.label.first else {
            return false
        }
        return ch.isASCII && ch.isLetter
    }

    private func isHoldableVoiceKey(_ key: LayoutKey?) -> Bool {
        guard let key else { return false }
        return key.action == .voice && key.control != "voice_panel_back"
    }

    // MARK: - Multi-Touch Rollover, Swipe-Up Secondary, Cursor Slide & Spacebar Push-to-Talk

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if activePress?.key.control == "tool_edit" || ((activePress != nil || touches.count > 1) &&
            touches.contains(where: { hitTestKey(at: $0.location(in: self))?.control == "tool_edit" })) {
            touchesCancelled(touches, with: event)
            return
        }
        for touch in touches {
            let pt = touch.location(in: self)
            if activePress == nil && modeMenu.isEmpty && !notice.isEmpty && noticeBounds.contains(pt) {
                clearNotice?.cancel()
                notice = ""
                setNeedsDisplay()
                return // No active press, so this touch cannot select a candidate on release.
            }
            if let press = activePress, !press.choices.isEmpty || press.key.control == "mode_choice" {
                cancelTimers()
                activePress = nil
                modeMenu = []
                setNeedsDisplay()
                return
            }
            if !modeMenu.isEmpty {
                if let item = modeMenu.first(where: { $0.bounds.contains(pt) }) {
                    activePress = ActivePress(touch: touch, key: item, point: pt, session: uiState.sessionId)
                } else {
                    modeMenu = []
                }
                setNeedsDisplay()
                return
            }
            let hit = hitTestKey(at: pt)

            if let existing = activePress {
                if isHoldableVoiceKey(existing.key) || existing.heldSpaceVoice {
                    if hit == nil || (hit?.action == nil && (hit?.control.isEmpty ?? true)) {
                        return
                    }
                    cancelTimers()
                    onAction?(.voiceCancel)
                    activePress = nil
                } else {
                    finishPress(existing, at: existing.lastPoint, event: event)
                }
            }

            if !modeMenu.isEmpty { return }
            guard let hit else { continue }
            if hit.action == .nextInputMode, let event {
                onNextInputModeTouch?(self, event)
                return
            }

            if hit.action != nil || (!hit.control.isEmpty && hit.control != "candidate_grid_background") {
                triggerHaptic()
            }
            notice = ""
            // Taking the first readable proxy snapshot can refresh the idle session.
            let moveCaret = hit.control == "tool_edit" ? beginCursorDrag?() : nil
            let press = ActivePress(touch: touch, key: hit, point: pt, session: uiState.sessionId)
            activePress = press
            setNeedsDisplay()

            if hit.control == "tool_edit" {
                let hold = DispatchWorkItem { [weak self, weak press] in
                    guard let self, let press, self.activePress === press,
                          press.session == self.uiState.sessionId else { return }
                    press.consumed = true
                }
                editHoldWorkItem = hold
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350), execute: hold)
                press.moveCaret = moveCaret
            } else if hit.gesture == .backspace {
                scheduleBackspaceRepeat()
            } else if isHoldableVoiceKey(hit) && !uiState.privateInput {
                onAction?(.voiceDown)
                scheduleVoiceHold(for: press)
            } else if hit.gesture == .cursorAndSpaceVoice && !uiState.privateInput && !uiState.composition.active && uiState.voiceStatus.isEmpty {
                scheduleSpacebarPushToTalk(for: press)
            } else if case .select(_, let cand, _) = hit.action, MigalaPanels.isChinese(panel) {
                scheduleCandidateLongPress(candidate: cand, for: press)
            } else if hit.gesture == .tap && (hit.secondaryAction != nil || supportsChoices(hit)) {
                scheduleSecondaryHold(for: press)
            }
        }
    }

    // Tracking events can precede a delayed main-queue deadline. Include the
    // release sample, which may be the only event after the hold threshold.
    private func trackEdit(_ press: ActivePress, at point: CGPoint) {
        guard press.session == uiState.sessionId else { return }
        if press.touch.timestamp - press.downTime >= 0.350 { press.consumed = true }
        press.lastPoint = point
        guard press.consumed else {
            press.caretMinX = point.x
            press.caretMaxX = point.x
            if !press.key.bounds.insetBy(dx: -10, dy: -10).contains(point) {
                cancelTimers()
                activePress = nil
                setNeedsDisplay()
            }
            return
        }
        // Keep both turning points. A sub-point tremor must not discard
        // accumulated travel, and reversing 13 pt must always undo one step.
        press.caretMinX = min(press.caretMinX, point.x)
        press.caretMaxX = max(press.caretMaxX, point.x)
        let right = point.x - press.caretMinX
        let left = point.x - press.caretMaxX
        let steps = Int((right > -left ? right : left) / 13)
        guard steps != 0 else { return }
        if steps > 0 {
            press.caretMinX += CGFloat(steps) * 13
            press.caretMaxX = point.x
        } else {
            press.caretMaxX += CGFloat(steps) * 13
            press.caretMinX = point.x
        }
        if press.moveCaret?(steps) != true { press.moveCaret = nil }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let press = activePress, touches.contains(press.touch) else { return }
        let pt = press.touch.location(in: self)
        let dx = pt.x - press.startPoint.x
        let dy = pt.y - press.startPoint.y

        if press.key.control == "tool_edit" {
            trackEdit(press, at: pt)
            return
        }
        if !press.choices.isEmpty {
            press.selected = choice(for: press, at: pt)
            setNeedsDisplay()
            return
        }
        if press.key.control == "mode_icon" || press.key.control == "mode_choice" {
            press.leftBounds = !press.key.bounds.contains(pt)
            setNeedsDisplay()
            return
        }
        if isHoldableVoiceKey(press.key) || press.heldSpaceVoice {
            let swipeLeft = dx < -24 && abs(dx) > abs(dy)
            let swipeUp = press.heldSpaceVoice && dy < -32 && abs(dy) > abs(dx)
            if !press.consumed && (swipeLeft || swipeUp) {
                press.consumed = true
                cancelTimers()
                onAction?(.voiceCancel)
                activePress = nil
                setNeedsDisplay()
            }
            return
        }

        if press.key.gesture == .tap {
            if uiState.settings.chineseMode.preciseLetter(on: press.key.label, dx: dx, dy: dy) != nil {
                secondaryHoldWorkItem?.cancel()
            }
            if press.key.secondaryAction != nil && !press.consumed {
                let swipeUp = dy < -20 && abs(dy) > abs(dx) * 1.15
                if press.swipedUpSecondary != swipeUp {
                    press.swipedUpSecondary = swipeUp
                    if swipeUp {
                        secondaryHoldWorkItem?.cancel()
                        triggerHaptic()
                    }
                    setNeedsDisplay()
                }
                if swipeUp {
                    press.leftBounds = false
                    return
                }
            }
            let margin = max(14, press.key.bounds.height * 0.45)
            let forgiving = press.key.bounds.insetBy(dx: -margin, dy: -margin)
            let inside = forgiving.contains(pt)
            if press.leftBounds != !inside {
                press.leftBounds = !inside
                if press.leftBounds { secondaryHoldWorkItem?.cancel() }
                setNeedsDisplay()
            }
            return
        }

        let stepDx = pt.x - press.lastPoint.x
        let stepDy = pt.y - press.lastPoint.y

        switch press.key.gesture {
        case .sideScroll:
            if !press.dragged {
                let outX = pt.x < press.key.bounds.minX - 24 || pt.x > press.key.bounds.maxX + 24
                if press.leftBounds != outX {
                    press.leftBounds = outX
                    setNeedsDisplay()
                }
            }
            if abs(dy) > 12 || press.dragged {
                press.dragged = true
                press.leftBounds = false
                press.lastPoint = pt
                sideOffset = min(max(sideOffset - stepDy, 0), layoutEngine.sideLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .stripScroll:
            if !press.dragged {
                let outY = pt.y < -18 || pt.y > press.key.bounds.maxY + 22
                if press.leftBounds != outY {
                    press.leftBounds = outY
                    if outY { candidateLongPressItem?.cancel() }
                    setNeedsDisplay()
                }
            }
            if abs(dx) > 12 || press.dragged {
                press.dragged = true
                press.leftBounds = false
                press.lastPoint = pt
                cancelTimers()
                stripOffset = min(max(stripOffset - stepDx, 0), layoutEngine.stripLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .gridScroll:
            if !press.dragged {
                let outX = pt.x < press.key.bounds.minX - 24 || pt.x > press.key.bounds.maxX + 24
                if press.leftBounds != outX {
                    press.leftBounds = outX
                    if outX { candidateLongPressItem?.cancel() }
                    setNeedsDisplay()
                }
            }
            if abs(dy) > 12 || press.dragged {
                press.dragged = true
                press.leftBounds = false
                press.lastPoint = pt
                cancelTimers()
                gridOffset = min(max(gridOffset - stepDy, 0), layoutEngine.gridLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .cursorAndSpaceVoice:
            if abs(dx) > 10 || press.dragged {
                press.dragged = true
                cancelTimers()
                let steps = Int((pt.x - press.lastPoint.x) / 13.0)
                if steps != 0 {
                    press.lastPoint.x += CGFloat(steps) * 13.0
                    onAction?(.cursor(steps))
                }
            }
        case .backspace:
            if dx < -28 && abs(dx) > abs(dy) && !press.consumed {
                press.consumed = true
                cancelTimers()
                triggerHaptic(heavy: true)
                onAction?(.clear)
            }
        case .tap:
            break
        }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let press = activePress, touches.contains(press.touch) else { return }
        let pt = press.touch.location(in: self)
        finishPress(press, at: pt, event: event)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let press = activePress, (isHoldableVoiceKey(press.key) || press.heldSpaceVoice), !press.consumed {
            onAction?(.voiceCancel)
        }
        finishInputView()
    }

    private func finishPress(_ press: ActivePress, at point: CGPoint, event: UIEvent?) {
        cancelTimers()
        activePress = nil
        defer { setNeedsDisplay() }
        guard press.session == uiState.sessionId else { return }

        if press.key.control == "tool_edit" {
            trackEdit(press, at: point)
            if !press.consumed, press.key.bounds.contains(point), let action = press.key.action { onAction?(action) }
            return
        }
        if !press.choices.isEmpty {
            if press.blocked { showNotice("请先补全拼音或选词") }
            else if let item = choice(for: press, at: point) { onAction?(.mixed(item.label)) }
            return
        }
        if press.key.control == "mode_choice" {
            modeMenu = []
            if press.key.bounds.contains(point), let action = press.key.action { onAction?(action) }
            return
        }
        if press.key.control == "mode_icon" {
            if press.key.bounds.contains(point) {
                modeMenu = layoutEngine.modeMenu(anchor: press.key.bounds, area: activeArea, mode: uiState.settings.chineseMode)
            }
            return
        }
        if press.heldSpaceVoice {
            if !press.consumed {
                onAction?(.voiceRelease)
            }
            return
        }
        if isHoldableVoiceKey(press.key) {
            if !press.consumed {
                if press.heldVoice {
                    onAction?(.voiceRelease)
                } else if !press.leftBounds {
                    onAction?(.voice)
                }
            }
            return
        }

        guard !press.dragged, !press.consumed else { return }

        let key = press.key
        if case .pinyin = key.action, let letter = uiState.settings.chineseMode.preciseLetter(
            on: key.label, dx: point.x - press.startPoint.x, dy: point.y - press.startPoint.y
        ) {
            onAction?(.pinyin(letter))
            return
        }
        if press.swipedUpSecondary, let sec = key.secondaryAction {
            if supportsChoices(key), case .text(let value, _) = sec { onAction?(.mixed(value)) }
            else { onAction?(sec) }
            return
        }
        guard !press.leftBounds else { return }

        if key.control == "expand" || key.control == "readings" {
            expanded.toggle()
            gridOffset = 0
            rebuildKeys()
            return
        }
        if key.control == "shift" {
            let now = ProcessInfo.processInfo.systemUptime
            if shiftState == .once && (now - lastShiftTapTime) < 0.35 {
                shiftState = .caps
            } else if shiftState == .lower {
                shiftState = .once
            } else {
                shiftState = .lower
            }
            lastShiftTapTime = now
            rebuildKeys()
            return
        }
        if key.control.hasPrefix("tab:"), let idx = Int(key.control.dropFirst(4)) {
            symbolTab = idx
            rebuildKeys()
            return
        }
        if key.gesture == .backspace {
            return // First backspace already dispatched in touchesBegan
        }

        if let action = key.action {
            if case .lock = action, expanded, uiState.settings.chineseMode.isFourteen {
                resetCandidateControls()
                rebuildKeys()
            }
            if case .select = action, expanded {
                expanded = false
                gridOffset = 0
            }
            onAction?(action)
            if shiftState == .once, case .text = action {
                shiftState = .lower
                rebuildKeys()
            } else if shiftState == .once, case .pinyin = action {
                shiftState = .lower
                rebuildKeys()
            } else if case .select = action {
                rebuildKeys()
            }
        }
    }

    private func hitTestKey(at point: CGPoint) -> LayoutKey? {
        for key in keys.reversed() {
            if let clip = key.clip, !clip.contains(point) { continue }
            if key.bounds.contains(point) {
                return key
            }
        }
        return nil
    }

    private func scheduleBackspaceRepeat() {
        onAction?(.backspace)
        backspaceTimer?.invalidate()
        backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            self?.backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
                self?.onAction?(.backspace)
            }
        }
    }

    private func scheduleVoiceHold(for press: ActivePress) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activePress === press, !press.dragged, !press.consumed else { return }
            press.heldVoice = true
            self.triggerHaptic(heavy: true)
            self.onAction?(.voiceHold)
        }
        voiceHoldWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220), execute: item)
    }

    private func scheduleSpacebarPushToTalk(for press: ActivePress) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activePress === press, !press.dragged, !press.consumed else { return }
            press.heldSpaceVoice = true
            self.triggerHaptic(heavy: true)
            self.onAction?(.voiceDown)
            self.onAction?(.voiceHold)
            self.setNeedsDisplay()
        }
        spaceVoiceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(260), execute: item)
    }

    private func scheduleCandidateLongPress(candidate: Candidate, for press: ActivePress) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activePress === press, !press.dragged, !press.leftBounds else { return }
            press.consumed = true
            self.triggerHaptic(heavy: true)
            self.onAction?(.pin(candidate))
        }
        candidateLongPressItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(800), execute: item)
    }

    private func supportsChoices(_ key: LayoutKey) -> Bool {
        guard !uiState.privateInput, uiState.allowChinese, MigalaPanels.isChinese(panel) else { return false }
        switch key.action {
        case .pinyin(let ch): return ch.isLetter
        case .digit: return true
        default: return false
        }
    }

    private func choice(for press: ActivePress, at point: CGPoint) -> LayoutKey? {
        guard !press.blocked else { return nil }
        if press.key.control == "group_letter" { return press.choices.first { $0.bounds.contains(point) } }
        if abs(point.x - press.startPoint.x) < 9 && press.key.bounds.contains(point) {
            return press.choices.first { $0.action == press.key.secondaryAction }
                ?? press.choices.min { abs($0.bounds.midX - point.x) < abs($1.bounds.midX - point.x) }
        }
        return press.choices.first {
            point.x >= $0.bounds.minX && point.x < $0.bounds.maxX && point.y >= $0.bounds.minY && point.y <= press.key.bounds.maxY
        }
    }

    private func scheduleSecondaryHold(for press: ActivePress) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activePress === press, !press.dragged, !press.consumed, !press.leftBounds else { return }
            if self.supportsChoices(press.key) {
                press.blocked = !self.uiState.decoding && !self.uiState.composition.canMix(in: self.uiState.settings.chineseMode)
                press.choices = self.layoutEngine.holdChoices(for: press.key, area: self.activeArea)
                press.selected = self.choice(for: press, at: press.startPoint)
                self.triggerHaptic(heavy: true)
                self.setNeedsDisplay()
                return
            }
            guard let sec = press.key.secondaryAction else { return }
            press.consumed = true
            self.triggerHaptic(heavy: true)
            self.onAction?(sec)
            self.activePress = nil
            self.setNeedsDisplay()
        }
        secondaryHoldWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(320), execute: item)
    }

    private func cancelTimers() {
        editHoldWorkItem?.cancel()
        editHoldWorkItem = nil
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        voiceHoldWorkItem?.cancel()
        voiceHoldWorkItem = nil
        spaceVoiceWorkItem?.cancel()
        spaceVoiceWorkItem = nil
        candidateLongPressItem?.cancel()
        candidateLongPressItem = nil
        secondaryHoldWorkItem?.cancel()
        secondaryHoldWorkItem = nil
    }

    private func triggerHaptic(heavy: Bool = false) {
        guard uiState.settings.haptics else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        if heavy {
            style = .rigid
        } else {
            switch uiState.settings.hapticStrength {
            case 1: style = .light
            case 3: style = .medium
            default: style = .soft
            }
        }
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.impactOccurred()
    }
}

private extension UIBezierPath {
    func fill(with color: UIColor) {
        color.setFill()
        fill()
    }
}

internal extension UIColor {
    convenience init(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var rgb: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&rgb)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
#endif
