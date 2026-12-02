import CoreGraphics
import Foundation
import MigalaCoreKit

/// Platform-neutral preedit syllable segmentation helper shared by UIKit CoreGraphics renderer and unit tests.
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

    public static func buildSegments(for state: KeyboardUiState) -> [Segment] {
        let comp = state.composition
        guard comp.active else { return [] }
        let rawParts = comp.preedit
            .replacingOccurrences(of: "'", with: " ")
            .split(separator: " ")
            .map(String.init)
        guard !rawParts.isEmpty else {
            return [Segment(text: comp.preedit, locked: false, focused: true)]
        }
        let focusedSlot = comp.focusSlot ?? 0
        return rawParts.enumerated().map { idx, part in
            let spelling = comp.locks[idx] ?? part
            return Segment(
                text: spelling,
                locked: comp.locks[idx] != nil,
                focused: idx == focusedSlot
            )
        }
    }
}

#if canImport(UIKit)
import UIKit

public final class KeyboardCanvasView: UIView {
    public var onAction: ((KeyboardAction) -> Void)?
    public var onNextInputModeTouch: ((UIView, UIEvent) -> Void)?

    private let layoutEngine = KeyboardLayoutEngine(pointScale: 1.0)
    private var panel: String = MigalaPanels.chinese
    private var uiState = KeyboardUiState()
    private var theme = ImeThemeTokens.resolve(preset: .iosMinimal, darkMode: false)

    public private(set) var keys: [LayoutKey] = []
    private var expanded = false
    private var shiftState: KeyboardShiftState = .lower
    private var lastShiftTapTime: TimeInterval = 0
    private var symbolTab = 0
    private var sideOffset: CGFloat = 0
    private var stripOffset: CGFloat = 0
    private var gridOffset: CGFloat = 0
    private var preeditSegments: [PreeditFormatter.Segment] = []
    private var preeditSlotWidths: [CGFloat] = []

    private final class ActivePress {
        let touch: UITouch
        let key: LayoutKey
        let startPoint: CGPoint
        var lastPoint: CGPoint
        var dragged = false
        var consumed = false
        var heldVoice = false
        var heldSpaceVoice = false
        var swipedUpSecondary = false

        init(touch: UITouch, key: LayoutKey, point: CGPoint) {
            self.touch = touch
            self.key = key
            self.startPoint = point
            self.lastPoint = point
        }
    }

    private var activePress: ActivePress?
    private var backspaceTimer: Timer?
    private var voiceHoldWorkItem: DispatchWorkItem?
    private var spaceVoiceWorkItem: DispatchWorkItem?
    private var candidateLongPressItem: DispatchWorkItem?

    public var toolbarMicFrame: CGRect? {
        keys.first(where: { $0.control == "toolbar_mic" })?.bounds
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
        let panelChanged = self.panel != panel
        self.panel = panel
        self.uiState = state
        self.theme = ImeThemeTokens.resolve(preset: state.settings.themePreset, darkMode: darkMode)
        self.backgroundColor = UIColor(hexString: theme.background)

        if oldState.voiceStatus == state.voiceStatus
            && oldState.voiceRecording == state.voiceRecording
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
        if oldState.composition.pinyinChoices != state.composition.pinyinChoices || oldState.composition.active != state.composition.active {
            sideOffset = 0
        }
        if state.composition.candidates.isEmpty {
            expanded = false
        }
        recomputePreeditMetrics()
        rebuildKeys()
        setNeedsDisplay()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        recomputePreeditMetrics()
        rebuildKeys()
        setNeedsDisplay()
    }

    private func recomputePreeditMetrics() {
        preeditSegments = PreeditFormatter.buildSegments(for: uiState)
        let font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        preeditSlotWidths = preeditSegments.map { seg in
            let textW = (seg.text as NSString).size(withAttributes: [.font: font]).width
            return textW + (seg.focused ? 22 : 14)
        }
    }

    private func rebuildKeys() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let candFont = UIFont.systemFont(ofSize: 17 * theme.fontScale, weight: .regular)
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
                (word as NSString).size(withAttributes: [.font: candFont]).width + 24
            }
        )
    }

    // MARK: - CoreGraphics Drawing (Minimalist iOS Native Surfaces + 13-Bar Voice Panel)

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        let bgColor = UIColor(hexString: theme.background)
        let fgColor = UIColor(hexString: theme.foreground)
        let accentColor = UIColor(hexString: theme.accent)
        let keySurface = dark ? UIColor(hexString: "#48484A") : UIColor.white
        let fnSurface = dark ? UIColor(hexString: "#2C2C2E") : UIColor(hexString: "#AEB3BE")
        let pressedSurface = dark ? UIColor(hexString: "#636366") : UIColor(hexString: "#BCC1CC")
        let mutedColor = dark ? UIColor(hexString: "#98989F") : UIColor(hexString: "#555962")
        let aiPillColor = dark ? UIColor(hexString: "#2E234E") : UIColor(hexString: "#EDE9FE")
        let aiTextColor = dark ? UIColor(hexString: "#C4B5FD") : UIColor(hexString: "#6D28D9")
        let voiceRed = dark ? UIColor(hexString: "#FF453A") : UIColor(hexString: "#FF3B30")

        ctx.setFillColor(bgColor.cgColor)
        ctx.fill(bounds)

        // Preedit syllable capsules row
        if uiState.voiceStatus.isEmpty && uiState.composition.active && !preeditSegments.isEmpty {
            var px: CGFloat = 8
            let pillFont = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            for (idx, seg) in preeditSegments.enumerated() where idx < preeditSlotWidths.count {
                let w = preeditSlotWidths[idx]
                let pillRect = CGRect(x: px, y: 3, width: w, height: layoutEngine.preeditHeight - 6)
                let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: pillRect.height / 2)
                if seg.focused {
                    accentColor.withAlphaComponent(dark ? 0.28 : 0.16).setFill()
                    pillPath.fill()
                } else if seg.locked {
                    fnSurface.withAlphaComponent(0.55).setFill()
                    pillPath.fill()
                }
                let display = seg.focused ? "\(seg.text) ▾" : seg.text
                let color = seg.focused ? accentColor : fgColor
                drawCenteredText(display, in: pillRect, font: pillFont, color: color)
                px += w + 4
            }
        }

        // Immersive Voice Central Card (`天枢离线语音 · 免跳转`)
        if !uiState.voiceStatus.isEmpty {
            drawImmersiveVoiceCard(
                ctx: ctx,
                fgColor: fgColor,
                mutedColor: mutedColor,
                cardSurface: keySurface,
                accentColor: accentColor,
                voiceRed: voiceRed
            )
        }

        // Render keys
        for key in keys {
            if key.control.hasPrefix("preedit_slot_") { continue }
            ctx.saveGState()
            if let clip = key.clip {
                ctx.clip(to: clip)
            }
            let isPressed = activePress?.key == key
            if key.plain {
                if key.aiHighlight {
                    let pill = key.bounds.insetBy(dx: 3, dy: 5)
                    UIBezierPath(roundedRect: pill, cornerRadius: 8).fill(with: aiPillColor)
                } else if isPressed {
                    let pill = key.bounds.insetBy(dx: 2, dy: 3)
                    UIBezierPath(roundedRect: pill, cornerRadius: 6).fill(with: pressedSurface.withAlphaComponent(0.5))
                }
                let txtColor: UIColor
                if key.aiHighlight {
                    txtColor = aiTextColor
                } else if key.accent {
                    txtColor = accentColor
                } else if key.mutedText {
                    txtColor = mutedColor
                } else {
                    txtColor = fgColor
                }
                let weight: UIFont.Weight = (key.accent || key.aiHighlight) ? .semibold : .regular
                let labelStr = key.aiHighlight && !key.label.contains("✦") ? "✦ \(key.label)" : key.label
                drawCenteredText(labelStr, in: key.bounds, font: .systemFont(ofSize: 16 * theme.fontScale, weight: weight), color: txtColor)
            } else {
                let insetBounds = key.bounds.insetBy(dx: 3, dy: 3.5)
                let corner = theme.keyCornerRadiusPt
                // Subtle iOS keycap bottom shadow
                let shadowRect = insetBounds.offsetBy(dx: 0, dy: 1.0)
                UIBezierPath(roundedRect: shadowRect, cornerRadius: corner)
                    .fill(with: UIColor(hexString: theme.keyShadowColor).withAlphaComponent(dark ? 0.45 : 0.35))

                let fill: UIColor
                let textColor: UIColor
                if key.control == "return_key" && key.accent {
                    fill = isPressed ? accentColor.withAlphaComponent(0.8) : accentColor
                    textColor = .white
                } else if key.control == "voice_panel_primary" || key.control == "voice_panel_bootstrap" {
                    fill = uiState.voiceRecording ? voiceRed : accentColor
                    textColor = .white
                } else if !key.control.isEmpty && key.control != "space_key" {
                    fill = isPressed ? pressedSurface : fnSurface
                    textColor = key.accent ? accentColor : (key.mutedText ? mutedColor : fgColor)
                } else {
                    fill = isPressed ? pressedSurface : keySurface
                    textColor = key.mutedText ? mutedColor : fgColor
                }
                UIBezierPath(roundedRect: insetBounds, cornerRadius: corner).fill(with: fill)

                if !key.cornerHint.isEmpty {
                    let cFont = UIFont.systemFont(ofSize: 9.5 * theme.fontScale, weight: .regular)
                    let cSize = (key.cornerHint as NSString).size(withAttributes: [.font: cFont])
                    let pt = CGPoint(x: insetBounds.maxX - cSize.width - 4.5, y: insetBounds.minY + 2.0)
                    (key.cornerHint as NSString).draw(at: pt, withAttributes: [.font: cFont, .foregroundColor: mutedColor])
                }

                if key.hint.isEmpty {
                    let fontSize: CGFloat = key.label.count > 2 ? 14.5 : 18.0
                    drawCenteredText(
                        key.label,
                        in: insetBounds,
                        font: .systemFont(ofSize: fontSize * theme.fontScale, weight: key.accent ? .semibold : .regular),
                        color: textColor
                    )
                } else {
                    let topRect = CGRect(x: insetBounds.minX, y: insetBounds.minY + 2, width: insetBounds.width, height: insetBounds.height * 0.56)
                    let botRect = CGRect(x: insetBounds.minX + 2, y: insetBounds.minY + insetBounds.height * 0.52, width: insetBounds.width - 4, height: insetBounds.height * 0.44)
                    drawCenteredText(key.label, in: topRect, font: .systemFont(ofSize: 16.5 * theme.fontScale, weight: .medium), color: textColor)
                    drawCenteredText(key.hint, in: botRect, font: .systemFont(ofSize: 9.5 * theme.fontScale, weight: .regular), color: mutedColor)
                }
            }
            ctx.restoreGState()
        }
    }

    private func drawImmersiveVoiceCard(
        ctx: CGContext,
        fgColor: UIColor,
        mutedColor: UIColor,
        cardSurface: UIColor,
        accentColor: UIColor,
        voiceRed: UIColor
    ) {
        let cardTop = layoutEngine.headerHeight + 8
        let cardBottom = max(cardTop + 60, bounds.height - 64)
        let cardRect = CGRect(x: 12, y: cardTop, width: bounds.width - 24, height: cardBottom - cardTop)
        UIBezierPath(roundedRect: cardRect, cornerRadius: 14).fill(with: cardSurface)

        // Badge in upper-right of card
        let badgeW: CGFloat = 118
        let badgeRect = CGRect(x: cardRect.maxX - badgeW - 10, y: cardRect.minY + 8, width: badgeW, height: 20)
        UIBezierPath(roundedRect: badgeRect, cornerRadius: 10).fill(with: accentColor.withAlphaComponent(0.12))
        drawCenteredText(uiState.voiceEngineBadge, in: badgeRect, font: .systemFont(ofSize: 10, weight: .semibold), color: accentColor)

        let cx = cardRect.midX
        let waveCy = cardRect.minY + cardRect.height * 0.38
        if uiState.voiceRecording {
            let norm = min(max(CGFloat(uiState.voiceLevel) / 9000.0, 0.08), 1.0)
            let weights: [CGFloat] = [0.28, 0.45, 0.62, 0.80, 0.94, 1.0, 0.86, 1.0, 0.90, 0.76, 0.58, 0.42, 0.26]
            let barW: CGFloat = 3.6
            let step: CGFloat = 8.4
            let startX = cx - CGFloat(weights.count - 1) * step / 2.0
            for (i, w) in weights.enumerated() {
                let x = startX + CGFloat(i) * step
                let halfH = 3.5 + 16.0 * norm * w
                let barRect = CGRect(x: x - barW / 2, y: waveCy - halfH, width: barW, height: halfH * 2)
                UIBezierPath(roundedRect: barRect, cornerRadius: 1.8).fill(with: voiceRed)
            }
        } else {
            let circleRect = CGRect(x: cx - 18, y: waveCy - 18, width: 36, height: 36)
            UIBezierPath(ovalIn: circleRect).fill(with: (uiState.voiceError ? voiceRed : accentColor).withAlphaComponent(0.15))
            drawCenteredText("🎤", in: circleRect, font: .systemFont(ofSize: 18), color: uiState.voiceError ? voiceRed : accentColor)
        }

        let titleRect = CGRect(x: cardRect.minX + 14, y: cardRect.minY + cardRect.height * 0.58, width: cardRect.width - 28, height: 22)
        drawCenteredText(
            uiState.voiceStatus,
            in: titleRect,
            font: .systemFont(ofSize: 15.5, weight: .bold),
            color: uiState.voiceError ? voiceRed : fgColor
        )

        let sub = uiState.voiceSubtitle.isEmpty ? "离线语音引擎本地内存处理 · 零网络传输" : uiState.voiceSubtitle
        let subRect = CGRect(x: cardRect.minX + 14, y: titleRect.maxY + 1, width: cardRect.width - 28, height: 18)
        drawCenteredText(sub, in: subRect, font: .systemFont(ofSize: 11.5, weight: .regular), color: mutedColor)
    }

    private func drawCenteredText(_ string: String, in rect: CGRect, font: UIFont, color: UIColor) {
        guard !string.isEmpty, rect.width > 2, rect.height > 2 else { return }
        var effectiveFont = font
        var size = (string as NSString).size(withAttributes: [.font: effectiveFont])
        if size.width > rect.width - 4 && effectiveFont.pointSize > 9 {
            let scale = max(0.65, (rect.width - 4) / size.width)
            effectiveFont = effectiveFont.withSize(effectiveFont.pointSize * scale)
            size = (string as NSString).size(withAttributes: [.font: effectiveFont])
        }
        let drawPt = CGPoint(
            x: rect.minX + (rect.width - size.width) / 2.0,
            y: rect.minY + (rect.height - size.height) / 2.0
        )
        (string as NSString).draw(at: drawPt, withAttributes: [
            .font: effectiveFont,
            .foregroundColor: color,
        ])
    }

    // MARK: - Multi-Touch Rollover, Cursor Slide & Spacebar Push-to-Talk

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            // Multi-touch rollover: settle previous active thumb press immediately
            if let existing = activePress {
                finishPress(existing, at: existing.lastPoint, event: event)
            }
            let pt = touch.location(in: self)
            guard let hit = hitTestKey(at: pt) else { continue }
            if hit.action == .nextInputMode, let event {
                onNextInputModeTouch?(self, event)
                return
            }

            triggerHaptic()
            let press = ActivePress(touch: touch, key: hit, point: pt)
            activePress = press
            setNeedsDisplay()

            if hit.gesture == .backspace {
                scheduleBackspaceRepeat()
            } else if hit.action == .voice && !uiState.privateInput && !uiState.voiceRecording {
                onAction?(.voiceDown)
                scheduleVoiceHold(for: press)
            } else if hit.gesture == .cursorAndSpaceVoice && !uiState.privateInput && !uiState.composition.active && uiState.voiceStatus.isEmpty {
                scheduleSpacebarPushToTalk(for: press)
            } else if case .select(_, let cand) = hit.action {
                scheduleCandidateLongPress(candidate: cand, for: press)
            }
        }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let press = activePress, touches.contains(press.touch) else { return }
        let pt = press.touch.location(in: self)
        let dx = pt.x - press.startPoint.x
        let dy = pt.y - press.startPoint.y
        let stepDx = pt.x - press.lastPoint.x
        let stepDy = pt.y - press.lastPoint.y
        press.lastPoint = pt

        if press.heldVoice || press.heldSpaceVoice {
            if dx < -42 || dy < -48 {
                press.consumed = true
                cancelTimers()
                onAction?(.voiceCancel)
                activePress = nil
                setNeedsDisplay()
            }
            return
        }

        switch press.key.gesture {
        case .sideScroll:
            if abs(dy) > 8 {
                press.dragged = true
                sideOffset = min(max(sideOffset - stepDy, 0), layoutEngine.sideLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .stripScroll:
            if abs(dx) > 8 {
                press.dragged = true
                cancelTimers()
                stripOffset = min(max(stripOffset - stepDx, 0), layoutEngine.stripLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .gridScroll:
            if abs(dy) > 8 {
                press.dragged = true
                cancelTimers()
                gridOffset = min(max(gridOffset - stepDy, 0), layoutEngine.gridLimit)
                rebuildKeys()
                setNeedsDisplay()
            }
        case .cursorAndSpaceVoice:
            if abs(dx) > 14 {
                press.dragged = true
                cancelTimers()
                let steps = Int(stepDx / 14.0)
                if steps != 0 {
                    onAction?(.cursor(steps))
                }
            }
        case .backspace:
            // Swipe left on Backspace clears entire active composition!
            if dx < -32 && !press.consumed {
                press.consumed = true
                cancelTimers()
                onAction?(.clear)
            }
        case .tap:
            if dy < -26, press.key.secondaryAction != nil {
                press.swipedUpSecondary = true
            }
        }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let press = activePress, touches.contains(press.touch) else { return }
        let pt = press.touch.location(in: self)
        finishPress(press, at: pt, event: event)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelTimers()
        if let press = activePress, (press.heldVoice || press.heldSpaceVoice) {
            onAction?(.voiceCancel)
        }
        activePress = nil
        setNeedsDisplay()
    }

    private func finishPress(_ press: ActivePress, at point: CGPoint, event: UIEvent?) {
        cancelTimers()
        activePress = nil
        defer { setNeedsDisplay() }

        if press.heldVoice || press.heldSpaceVoice {
            if !press.consumed {
                onAction?(.voiceRelease)
            }
            return
        }
        guard !press.dragged, !press.consumed else { return }

        let key = press.key
        if press.swipedUpSecondary, let sec = key.secondaryAction {
            onAction?(sec)
            return
        }

        if key.control == "expand" {
            expanded.toggle()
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

        if let action = key.action {
            onAction?(action)
            if shiftState == .once, case .text = action {
                shiftState = .lower
                rebuildKeys()
            } else if shiftState == .once, case .pinyin = action {
                shiftState = .lower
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
            guard let self, self.activePress === press, !press.dragged else { return }
            press.consumed = true
            self.triggerHaptic(heavy: true)
            self.onAction?(.pin(candidate))
        }
        candidateLongPressItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450), execute: item)
    }

    private func cancelTimers() {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        voiceHoldWorkItem?.cancel()
        voiceHoldWorkItem = nil
        spaceVoiceWorkItem?.cancel()
        spaceVoiceWorkItem = nil
        candidateLongPressItem?.cancel()
        candidateLongPressItem = nil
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
