package org.zacard.migalaime.ui

import android.content.Context
import android.content.res.Configuration
import android.database.ContentObserver
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.media.AudioAttributes
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import android.util.LruCache
import android.text.TextUtils
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.OverScroller
import android.widget.PopupMenu
import org.zacard.migalaime.spi.MixedPosition
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.ImeThemePreset
import org.zacard.migalaime.spi.ImeThemeTokens
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardPanelProvider
import org.zacard.migalaime.spi.KeyboardPanelView
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.OneHandedMode
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.UtilityKind
import kotlin.math.abs
import kotlin.math.roundToInt

// AOSP 15 declares this System setting @Readable. The field itself is outside the public SDK.
internal const val KEYBOARD_VIBRATION_SETTING = "keyboard_vibration_enabled"

fun keyboardTheme(context: Context, preset: ImeThemePreset = ImeThemePreset.IosMinimal): ImeThemeTokens {
    val dark = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    return when (preset) {
        ImeThemePreset.IosMinimal -> if (dark) {
            ImeThemeTokens("#1C1C1E", "#FFFFFF", "#0A84FF", 5.5f, 1f, 1f, "#000000")
        } else {
            ImeThemeTokens("#D1D4DB", "#000000", "#007AFF", 5.5f, 1f, 1f, "#898A8D")
        }
        ImeThemePreset.WeChatClean -> if (dark) {
            ImeThemeTokens("#191B1E", "#F2F4F7", "#07C160", 6.5f, 1f, 1f, "#0B0C0E")
        } else {
            ImeThemeTokens("#ECEFF3", "#181B20", "#07C160", 6.5f, 1f, 1f, "#CFD5DF")
        }
        ImeThemePreset.PureLight -> if (dark) {
            ImeThemeTokens("#121316", "#F5F6F9", "#3B82F6", 6.0f, 1f, 1f, "#08090B")
        } else {
            ImeThemeTokens("#F4F5F8", "#111827", "#2563EB", 6.0f, 0.8f, 1f, "#DCE0E8")
        }
        ImeThemePreset.MorandiViolet -> if (dark) {
            ImeThemeTokens("#1C1926", "#F5F3FF", "#A78BFA", 6.5f, 1f, 1f, "#0D0B14")
        } else {
            ImeThemeTokens("#EAE6F3", "#1E1B2E", "#7C3AED", 6.5f, 1f, 1f, "#C6BEDA")
        }
    }
}

fun defaultKeyboardPanels(): List<KeyboardPanelProvider> = listOf(
    Panels.Chinese,
    Panels.FullPinyin,
    Panels.English,
    Panels.Number,
    Panels.Symbols,
    Panels.Edit,
    Panels.Phrases,
).map { StandardPanel(it) }

private class StandardPanel(override val panelId: String) : KeyboardPanelProvider {
    override fun createView(context: Context, theme: ImeThemeTokens, onAction: (KeyboardAction) -> Unit): KeyboardPanelView =
        KeyboardView(context, panelId, theme, onAction)
}

internal class KeyboardView(
    context: Context,
    private val panel: String,
    private val theme: ImeThemeTokens,
    private val onAction: (KeyboardAction) -> Unit,
) : KeyboardPanelView(context) {
    private val dp = resources.displayMetrics.density
    private val keyInsetX = 2.6f * dp
    private val keyInsetY = 3.2f * dp
    private data class CandidateLayoutKey(val label: String, val width: Int, val bold: Boolean)
    private val candidateLayouts = LruCache<CandidateLayoutKey, StaticLayout>(128)
    private val candidateRegular = expandedCandidatePaint(false)
    private val candidateBold = expandedCandidatePaint(true)
    private val layout = KeyboardLayout(
        dp,
        expandedCandidateWidth = { label, bold ->
            val paint = if (bold) candidateBold else candidateRegular
            kotlin.math.ceil(Layout.getDesiredWidth(label, paint)) + 12 * dp + 1
        },
        expandedCandidateHeight = { label, bold, width ->
            expandedCandidateLayout(label, bold, width).height + 12 * dp
        },
    )
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.6f * dp
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val iconFillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val iconBounds = RectF()
    private val iconPath = Path()
    private val text = TextPaint(Paint.ANTI_ALIAS_FLAG)
    private val labelBounds = RectF()
    private val keyBounds = RectF()
    private val foreground = Color.parseColor(theme.foreground)
    private val accent = Color.parseColor(theme.accent)
    private val dark = Color.red(foreground) > 128

    // iOS Native Minimalist-tuned surfaces (adapting gracefully to all 4 presets)
    private val bgHex = theme.background.uppercase()
    private val isIos = bgHex == "#D1D4DB" || bgHex == "#1C1C1E"
    private val headerSurface = when {
        isIos && dark -> Color.parseColor("#242426")
        isIos && !dark -> Color.parseColor("#D5D8DF")
        dark -> Color.parseColor("#202228")
        else -> Color.parseColor("#F5F7FB")
    }
    private val surface = when {
        isIos && dark -> Color.parseColor("#48484A")
        dark -> Color.parseColor("#30333C")
        else -> Color.parseColor("#FFFFFF")
    }
    private val controlSurface = when {
        isIos && dark -> Color.parseColor("#2C2C2E")
        isIos && !dark -> Color.parseColor("#AEB3BE")
        dark -> Color.parseColor("#242730")
        else -> Color.parseColor("#D6DCE6")
    }
    private val hintSurface = when {
        isIos && dark -> Color.parseColor("#262628")
        isIos && !dark -> Color.parseColor("#C2C6D0")
        dark -> Color.parseColor("#282B34")
        else -> Color.parseColor("#DCE2EB")
    }
    private val pressed = Color.parseColor(if (dark) "#636366" else "#BCC1CC")
    private val selected = Color.parseColor(if (dark) "#3A3A3C" else "#E2E6EE")
    private val accentPill = Color.argb(if (dark) 56 else 34, Color.red(accent), Color.green(accent), Color.blue(accent))
    private val shuangpinInk = Color.parseColor(if (dark) "#E0E0E6" else "#424752")
    private val typoOrange = Color.parseColor(if (dark) "#FBBF24" else "#D97706")
    private val returnSurface = accent
    private val returnPressed = Color.argb(
        255,
        (Color.red(accent) * 0.82f).toInt(),
        (Color.green(accent) * 0.82f).toInt(),
        (Color.blue(accent) * 0.82f).toInt(),
    )
    private val muted = Color.parseColor(if (dark) "#98989F" else "#555962")
    private val voiceSurface = Color.parseColor(if (dark) "#FF453A" else "#FF3B30")
    private val voiceErrorSurface = Color.parseColor(if (dark) "#6B4B24" else "#8A5B1C")
    private val separator = Color.parseColor(if (dark) "#323236" else "#BEC3CE")
    private val candidateDivider = Color.parseColor(if (dark) "#38383C" else "#C5CAD4")
    private val shadow = Color.parseColor(theme.keyShadowColor)

    private val viewConfig = ViewConfiguration.get(context)
    private val slop = viewConfig.scaledTouchSlop
    private val minFlingVelocity = viewConfig.scaledMinimumFlingVelocity
    private val maxFlingVelocity = viewConfig.scaledMaximumFlingVelocity
    private val scroller = OverScroller(context)
    private var flingGesture: Gesture? = null
    private var velocityTracker: VelocityTracker? = null
    private val touchVibrator by lazy { context.getSystemService(Vibrator::class.java) }
    private val vibrationAttributes by lazy {
        AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
    }
    private var cachedSystemHapticAllowed: Boolean? = null
    private var observerRegistered = false
    private val hapticObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) {
            cachedSystemHapticAllowed = readSystemHapticAllowed()
        }
    }

    private data class PreeditSeg(val text: String, val locked: Boolean, val focused: Boolean)

    private var state = KeyboardUiState()
    private var finalAccent = Color.parseColor(state.settings.finalHighlight.color(state.settings.themePreset, dark))
    internal var keys = emptyList<Key>()
        private set
    private var expanded = false
    private var shift = Shift.Lower
    private var lastShift = -1L
    // KeyboardHost creates a fresh view on entry. Keep a manual choice across renders.
    private var selectedSymbolTab: Int? = null
    private var preeditSegments: List<PreeditSeg> = emptyList()
    private var preeditSlotWidths: List<Float> = emptyList()
    internal var pendingInitialLabel = ""
        private set
    private var sideOffset = 0f
    private var stripOffset = 0f
    private var gridOffset = 0f
    private var selectedSuffix: String? = null
    private var modeMenu = emptyList<Key>()
    private var press: Press? = null
    private var popup: PopupMenu? = null
    private var repeatCount = 0
    private val repeat = Runnable { repeatBackspace() }
    private val longPress = Runnable { openCandidateMenu() }
    private val editHold = Runnable {
        val active = press ?: return@Runnable
        if (active.key.control == "tool_edit" && active.session == state.sessionId) {
            active.consumed = true
            active.dragged = true
        }
    }
    private val mainFace = if (Build.VERSION.SDK_INT >= 28) Typeface.create(Typeface.DEFAULT, 600, false)
        else Typeface.create("sans-serif-medium", Typeface.NORMAL)
    private val secondaryHold = Runnable { triggerSecondaryHold() }
    private val flingStep = Runnable { stepFling() }
    private val voiceHold = Runnable {
        val active = press ?: return@Runnable
        if (isHoldableVoiceKey(active.key) && !active.dragged) {
            active.heldVoice = true
            if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.LONG_PRESS)
            onAction(KeyboardAction.VoiceHold)
        }
    }
    private val spaceVoiceHold = Runnable {
        val active = press ?: return@Runnable
        if (active.key.gesture == Gesture.Cursor && !active.dragged && !active.consumed &&
            !state.privateInput && !state.composition.active && state.voiceStatus.isEmpty()
        ) {
            active.heldSpaceVoice = true
            if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.LONG_PRESS)
            onAction(KeyboardAction.VoiceDown)
            onAction(KeyboardAction.VoiceHold)
            invalidate()
        }
    }

    private var notice = ""
    private val clearNotice = Runnable { notice = ""; invalidate() }
    private fun showNotice(value: String) {
        removeCallbacks(clearNotice)
        notice = value
        postDelayed(clearNotice, 1500)
        invalidate()
    }

    private data class Press(val id: Int, val key: Key, val x: Float, val y: Float, val session: Long) {
        var mixedPosition: MixedPosition? = null
        var candidatePosition: (() -> Boolean)? = null
        var blocked = false
        var lastX = x
        var lastY = y
        var dragged = false
        var consumed = false
        var heldVoice = false
        var heldSpaceVoice = false
        var leftBounds = false
        var swipedUpSecondary = false
        var choices = emptyList<Key>()
        var selected: Key? = null
        var moveCaret: ((Int) -> Boolean)? = null
        var preciseLetter: Char? = null
    }

    init {
        isClickable = true
        defaultFocusHighlightEnabled = false
        setBackgroundColor(Color.parseColor(theme.background))
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        cachedSystemHapticAllowed = readSystemHapticAllowed()
        registerHapticObserver()
        rebuild()
    }

    private fun registerHapticObserver() {
        if (observerRegistered) return
        try {
            val resolver = context.contentResolver
            @Suppress("DEPRECATION")
            resolver.registerContentObserver(Settings.System.getUriFor(Settings.System.HAPTIC_FEEDBACK_ENABLED), false, hapticObserver)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                resolver.registerContentObserver(Settings.System.getUriFor(KEYBOARD_VIBRATION_SETTING), false, hapticObserver)
            }
            observerRegistered = true
        } catch (_: RuntimeException) {
            Unit
        }
    }

    private fun unregisterHapticObserver() {
        if (!observerRegistered) return
        observerRegistered = false
        try {
            context.contentResolver.unregisterContentObserver(hapticObserver)
        } catch (_: RuntimeException) {
            Unit
        }
    }

    override fun render(state: KeyboardUiState) {
        val previous = this.state
        if (state == previous) return
        if (state.sessionId != previous.sessionId) clearInteraction()
        if (state.noticeId != previous.noticeId && state.notice.isNotEmpty()) showNotice(state.notice)
        press?.takeIf { it.choices.isNotEmpty() }?.let {
            it.blocked = !state.decoding && !state.composition.canMix(state.settings.chineseMode)
            if (it.blocked) it.selected = null
        }
        if (previous.settings != state.settings || previous.privateInput != state.privateInput ||
            previous.allowChinese != state.allowChinese || previous.voiceStatus != state.voiceStatus) {
            modeMenu = emptyList()
            if (press?.choices?.isNotEmpty() == true || press?.key?.control == "mode_choice" ||
                (Panels.isChinese(panel) && previous.privateInput != state.privateInput) || previous.settings.chineseMode != state.settings.chineseMode) cancelPress()
        }
        if (previous.settings.finalHighlight != state.settings.finalHighlight || previous.settings.themePreset != state.settings.themePreset) {
            finalAccent = Color.parseColor(state.settings.finalHighlight.color(state.settings.themePreset, dark))
        }
        this.state = state
        if (state.voiceStatus != previous.voiceStatus) {
            contentDescription = state.voiceStatus.takeIf { it.isNotEmpty() }
        }
        val layoutUnchanged = previous.copy(voiceLevel = state.voiceLevel) == state
        if (layoutUnchanged) {
            invalidate()
            return
        }
        val old = previous.composition
        val composition = state.composition
        val modeChanged = previous.settings.chineseMode != state.settings.chineseMode || previous.voiceStatus != state.voiceStatus
        val readingPanel = state.settings.chineseMode.isFourteen && composition.active
        val contextChanged = modeChanged || (!readingPanel && old.locks != composition.locks) ||
            (!readingPanel && old.candidates.isNotEmpty() && composition.candidates.isEmpty())
        // A digit queued before expanding may finish decoding after the grid opens. Existing slots stay valid.
        val appendedDigits = composition.digits.size > old.digits.size &&
            composition.digits.subList(0, old.digits.size) == old.digits
        val inputChanged = old.digits != composition.digits || old.preedit != composition.preedit
        // Consuming a prefix can also remove its reading locks. Keep the grid only for the exact remainder.
        val partial = inputChanged && !modeChanged && selectedSuffix != null && selectedSuffix == composition.preedit.replace("'", "")
        if (expanded && Panels.isChinese(panel) && !partial && (contextChanged || (inputChanged && !appendedDigits))) {
            expanded = false
            sideOffset = 0f
        }
        if (inputChanged || contextChanged || previous.predictions != state.predictions) {
            stopFling()
            stripOffset = 0f
            if (!partial) gridOffset = 0f
            selectedSuffix = null
        }
        if (old != state.composition || previous.schemeHints != state.schemeHints || previous.settings.chineseMode != state.settings.chineseMode) {
            updatePreeditDisplay(state)
        }
        val parityChanged = (old.digits.size % 2) != (state.composition.digits.size % 2)
        if (old.pinyinChoices != state.composition.pinyinChoices || old.active != state.composition.active || parityChanged) {
            sideOffset = 0f
        }
        if (composition.candidates.isEmpty() && !readingPanel) expanded = false
        rebuild()
    }

    private fun updatePreeditDisplay(state: KeyboardUiState) {
        val composition = state.composition
        if (!composition.active) {
            preeditSegments = emptyList()
            preeditSlotWidths = emptyList()
            pendingInitialLabel = ""
            return
        }
        val mode = state.settings.chineseMode
        if (mode.isLetterShuangpin) {
            val raw = composition.preedit.replace("'", "")
            val readings = composition.candidates.firstOrNull()?.pinyin.orEmpty().split(' ')
            preeditSegments = raw.chunked(2).take(raw.length / 2).mapIndexed { index, code ->
                val locked = composition.locks[index]
                PreeditSeg(locked ?: readings.getOrNull(index)?.ifEmpty { code } ?: code,
                    locked = locked != null, focused = composition.focusSlot == index)
            }
            pendingInitialLabel = if (raw.length % 2 == 0) "" else if (mode.isFourteen) {
                mode.groups.firstOrNull { it.first() == raw.last() } ?: raw.takeLast(1)
            } else raw.takeLast(1)
        } else if (mode == ChineseInputMode.T9Shuangpin) {
            val pairs = composition.digits.chunked(2)
            val pending = pairs.lastOrNull()?.singleOrNull()
            val completed = if (pending == null) pairs else pairs.dropLast(1)
            val bestReadingCand = composition.candidates.firstOrNull { it.consumedSyllables >= completed.size && completed.isNotEmpty() }
                ?: composition.candidates.firstOrNull()
            val readings = bestReadingCand?.pinyin.orEmpty().split(' ')
            preeditSegments = completed.mapIndexed { i, _ ->
                val locked = composition.locks[i]
                val baseText = locked ?: readings.getOrNull(i)?.takeIf { it.isNotEmpty() } ?: "…"
                val isFocused = (composition.focusSlot ?: 0) == i
                PreeditSeg(baseText, locked = locked != null, focused = isFocused)
            }
            pendingInitialLabel = pending?.let { layout.initials(it, state).joinToString("/") }.orEmpty()
        } else {
            val topReading = if (!composition.canMix(mode)) emptyList() else
                composition.candidates.firstOrNull()?.pinyin.orEmpty().split(' ').filter { it.isNotEmpty() }
            val lockedValues = composition.locks.values.toList()
            preeditSegments = if (topReading.isNotEmpty()) {
                topReading.mapIndexed { idx, syl ->
                    val isLocked = idx < lockedValues.size && lockedValues[idx] == syl
                    PreeditSeg(syl, locked = isLocked, focused = idx == 0 && topReading.size > 1)
                }
            } else if (composition.active) {
                listOf(PreeditSeg(composition.preedit, locked = false, focused = false))
            } else {
                emptyList()
            }
            pendingInitialLabel = ""
        }

        // Measure compact per-syllable visual capsule widths (`0..14dp` visual-only top pinyin bar)
        text.textSize = 9.8f * dp * theme.fontScale
        text.typeface = Typeface.DEFAULT_BOLD
        val pillPadX = 4.5f * dp
        preeditSlotWidths = preeditSegments.map { seg ->
            val label = if (seg.locked) "✓${seg.text}" else seg.text
            (text.measureText(label) + pillPadX * 2).coerceAtLeast(22 * dp)
        }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        modeMenu = emptyList()
        if (press?.choices?.isNotEmpty() == true || press?.key?.control in setOf("mode_choice", "tool_edit")) cancelPress()
        rebuild()
    }

    private fun activeArea(): RectF {
        val side = state.settings.oneHanded
        val gap = if (width >= 260 * dp) width * .18f else 0f
        return RectF(if (side == OneHandedMode.Right) gap else 0f, 0f,
            if (side == OneHandedMode.Left) width - gap else width.toFloat(), height.toFloat())
    }

    private fun rebuild() {
        if (width == 0 || height == 0) return
        text.textSize = 18 * dp * theme.fontScale
        text.typeface = Typeface.DEFAULT
        keys = layout.build(
            panel,
            width.toFloat(),
            height.toFloat(),
            state,
            expanded,
            shift,
            selectedSymbolTab ?: if (state.englishSymbols) 1 else 0,
            sideOffset,
            stripOffset,
            gridOffset,
        ) {
            text.measureText(it) + 24 * dp
        }
        stripOffset = stripOffset.coerceAtMost(layout.stripLimit)
        if (expanded) gridOffset = gridOffset.coerceAtMost(layout.gridLimit)
        invalidate()
    }

    private fun clearKey(): Key? {
        if (!state.settings.chineseMode.isFourteen || !state.composition.active) return null
        return keys.firstOrNull {
            it.action == KeyboardAction.Clear || (it.action as? KeyboardAction.Utility)?.kind == UtilityKind.Clear
        }
    }

    override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
        super.onInitializeAccessibilityNodeInfo(info)
        clearKey()?.let { info.addAction(AccessibilityNodeInfo.AccessibilityAction(R.id.clear_composition, it.label)) }
    }

    override fun performAccessibilityAction(action: Int, arguments: Bundle?): Boolean {
        if (action != R.id.clear_composition) return super.performAccessibilityAction(action, arguments)
        onAction(clearKey()?.action ?: return false)
        return true
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val area = activeArea()
        val activeLeft = area.left
        val activeRight = area.right

        // Clean iOS-style header strip (hidden during immersive voice mode for a unified clean canvas)
        if (state.voiceStatus.isEmpty()) {
            paint.color = headerSurface
            canvas.drawRect(activeLeft, 0f, activeRight, layout.headerHeight, paint)
            paint.color = separator
            canvas.drawRect(0f, 0f, width.toFloat(), 0.6f * dp, paint)
            canvas.drawRect(activeLeft, layout.headerHeight - 0.6f * dp, activeRight, layout.headerHeight, paint)
        } else {
            paint.color = separator
            canvas.drawRect(0f, 0f, width.toFloat(), 0.6f * dp, paint)
        }

        if (Panels.isChinese(panel) && state.composition.active && state.voiceStatus.isEmpty()) {
            drawPreeditBar(canvas, activeLeft, activeRight)
        }
        if (state.voiceStatus.isNotEmpty()) drawVoicePanel(canvas, activeLeft, activeRight)
        for (key in keys) drawKey(canvas, key)

        if (modeMenu.isNotEmpty()) {
            drawOptions(canvas, modeMenu, press?.key)
            return
        }
        val active = press
        if (active != null && active.choices.isNotEmpty()) {
            if (active.blocked) drawNotice(canvas, "请先补全拼音或选词", active.choices.first().bounds.top)
            else drawOptions(canvas, active.choices, active.selected)
            return
        }
        if (notice.isNotEmpty() && active == null) drawNotice(canvas, notice, 2 * dp)
        // Key press & swipe-up preview bubble
        val showLetterPopup = !state.privateInput && (panel == Panels.English || panel == Panels.FullPinyin) &&
            active != null && !active.leftBounds && !active.consumed && isPopupLetter(active.key)
        val showSecondaryPopup = !state.privateInput && active != null && active.swipedUpSecondary && active.key.secondaryAction != null
        if (showLetterPopup || showSecondaryPopup) {
            val cur = checkNotNull(press)
            val popupText = if (cur.swipedUpSecondary) {
                (cur.key.secondaryAction as? KeyboardAction.Text)?.value ?: "。"
            } else {
                cur.key.label
            }
            val center = cur.key.bounds.centerX()
            val size = 46 * dp
            val left = (center - size / 2).coerceIn(2 * dp, (width - size - 2 * dp).coerceAtLeast(2 * dp))
            val top = (cur.key.bounds.top - size + 4 * dp).coerceAtLeast(2 * dp)
            labelBounds.set(left, top, left + size, top + size)
            paint.color = shadow
            canvas.drawRoundRect(left, top + 1.5f * dp, left + size, top + size + 1.5f * dp, 8 * dp, 8 * dp, paint)
            paint.color = surface
            canvas.drawRoundRect(labelBounds, 8 * dp, 8 * dp, paint)
            drawLabel(canvas, popupText, labelBounds, 25f, if (cur.swipedUpSecondary) accent else foreground, bold = cur.swipedUpSecondary)
        }
    }

    private fun noticeBounds(): RectF {
        val area = activeArea()
        // Leave the reading button, candidate centres and expand control accessible.
        return RectF(area.left + 46 * dp, 1 * dp, area.right - 42 * dp, 25 * dp)
    }

    private fun drawNotice(canvas: Canvas, message: String, top: Float) {
        val area = activeArea()
        val half = minOf(101 * dp, area.width() / 2 - 3 * dp)
        if (press == null) labelBounds.set(noticeBounds())
        else labelBounds.set(area.centerX() - half, top, area.centerX() + half, top + 34 * dp)
        paint.color = foreground
        canvas.drawRoundRect(labelBounds, 8 * dp, 8 * dp, paint)
        drawLabel(canvas, message, labelBounds, 13f, surface, bold = true, shrink = true)
    }

    private fun drawOptions(canvas: Canvas, items: List<Key>, selectedKey: Key?) {
        val box = RectF(items.first().bounds).apply { union(items.last().bounds) }
        paint.color = shadow
        canvas.drawRoundRect(box.left, box.top, box.right, box.bottom + 2 * dp, 9 * dp, 9 * dp, paint)
        paint.color = surface
        canvas.drawRoundRect(box, 9 * dp, 9 * dp, paint)
        for (item in items) {
            val rect = item.bounds
            val selected = item == selectedKey || item.accent
            if (selected) {
                paint.color = if (item.accent) accentPill else pressed
                labelBounds.set(rect)
                labelBounds.inset(2 * dp, 2 * dp)
                canvas.drawRoundRect(labelBounds, 7 * dp, 7 * dp, paint)
            }
            if (item.control == "mode_choice") {
                val color = if (item.accent) accent else foreground
                labelBounds.set(rect.left, rect.top + 2 * dp, rect.right, rect.centerY())
                val title = (if (item.accent) "✓ " else "") + item.label.substringBefore('\n')
                drawLabel(canvas, title, labelBounds, 11f, if (item.accent) accent else shuangpinInk, shrink = true)
                labelBounds.set(rect.left, rect.centerY(), rect.right, rect.bottom - 2 * dp)
                drawLabel(canvas, item.label.substringAfter('\n'), labelBounds, 14f, color, bold = true, shrink = true)
            } else {
                drawLabel(canvas, item.label, rect, 20f, if (selected) accent else foreground, bold = selected, shrink = true)
            }
        }
    }

    private fun drawFinals(canvas: Canvas, key: Key, line: String, rect: RectF, size: Float) {
        if (line.isEmpty()) return
        text.textSize = size * theme.fontScale
        text.typeface = Typeface.DEFAULT_BOLD
        val total = text.measureText(line)
        val scale = minOf(1f, (rect.width() - 2 * dp).coerceAtLeast(0f) / total)
        canvas.save()
        canvas.scale(scale, 1f, rect.centerX(), rect.centerY())
        var x = rect.centerX() - total / 2
        val y = rect.centerY() - (text.ascent() + text.descent()) / 2
        for (part in line.split(' ')) {
            text.color = if (part in key.activeFinals) finalAccent else shuangpinInk
            canvas.drawText(part, x, y, text)
            x += text.measureText("$part ")
        }
        canvas.restore()
    }

    private fun drawPreeditBar(canvas: Canvas, leftEdge: Float, rightEdge: Float) {
        val labelRight = rightEdge - 8 * dp
        paint.color = candidateDivider
        canvas.drawRect(leftEdge + 8 * dp, layout.preeditHeight - 0.5f * dp, rightEdge - 8 * dp, layout.preeditHeight, paint)

        var x = leftEdge + 8 * dp
        val gap = 3.2f * dp
        text.textSize = 9.8f * dp * theme.fontScale
        text.typeface = Typeface.DEFAULT_BOLD
        val y = layout.preeditHeight / 2f - (text.ascent() + text.descent()) / 2f
        preeditSegments.forEachIndexed { index, seg ->
            if (x >= labelRight) return@forEachIndexed
            val pillW = preeditSlotWidths.getOrElse(index) { 22 * dp }
            val pillRight = (x + pillW).coerceAtMost(labelRight)
            if (pillRight - x < 12 * dp) return@forEachIndexed
            labelBounds.set(x, 1.2f * dp, pillRight, layout.preeditHeight - 1.5f * dp)
            paint.color = when {
                seg.focused -> accentPill
                seg.locked -> selected
                else -> controlSurface
            }
            canvas.drawRoundRect(labelBounds, 4f * dp, 4f * dp, paint)
            val label = if (seg.locked) "✓${seg.text}" else seg.text
            text.color = if (seg.locked || seg.focused) accent else foreground
            val tw = text.measureText(label)
            val tx = (labelBounds.centerX() - tw / 2f).coerceAtLeast(labelBounds.left + 2.5f * dp)
            canvas.drawText(label, tx, y, text)
            x = pillRight + gap
        }
        if (pendingInitialLabel.isNotEmpty() && x + 16 * dp <= labelRight) {
            text.textSize = 9.4f * dp * theme.fontScale
            text.typeface = Typeface.DEFAULT_BOLD
            val pendingWidth = (text.measureText(pendingInitialLabel) + 7 * dp).coerceAtMost(labelRight - x)
            labelBounds.set(x, 1.2f * dp, x + pendingWidth, layout.preeditHeight - 1.5f * dp)
            paint.color = accentPill
            canvas.drawRoundRect(labelBounds, 4f * dp, 4f * dp, paint)
            drawLabel(canvas, pendingInitialLabel, labelBounds, 9.4f, accent, bold = true, shrink = true)
        }
    }

    private fun drawWholeFinal(canvas: Canvas, key: Key, bounds: RectF) {
        val grouped = key.control == "group_letter"
        val valid = key.hint.isNotEmpty()
        val value = if (valid) key.hint else key.label
        val width = activeArea().width()
        // One size and horizontal scale for the entire layout, independent of the onset.
        val size = if (grouped) minOf(17f * dp, width / 22f) else minOf(15f * dp, width / 26f)
        text.typeface = mainFace
        text.textSize = minOf(size * theme.fontScale, bounds.height() * (if (grouped) .31f else .46f))
        text.color = if (valid) finalAccent else muted
        val fit = if (grouped) width / 6 - 7 * dp else width / 10 - 7 * dp
        val scale = minOf(1f, fit.coerceAtLeast(dp) / text.measureText("uang").coerceAtLeast(1f))
        val rows = if (valid && text.measureText(value) * scale > bounds.width() - dp) value.split(' ') else listOf(value)
        canvas.save()
        canvas.translate(bounds.centerX(), bounds.centerY())
        canvas.scale(scale, 1f)
        val lineHeight = text.textSize * 1.04f
        val first = -(text.ascent() + text.descent() + lineHeight * (rows.size - 1)) / 2
        rows.forEachIndexed { index, row ->
            canvas.drawText(row, -text.measureText(row) / 2, first + index * lineHeight, text)
        }
        canvas.restore()
    }

    private fun drawKey(canvas: Canvas, key: Key) {
        val bounds = keyBounds.apply { set(key.capBounds ?: key.bounds) }
        val down = press?.let { !it.leftBounds && it.key.bounds == key.bounds && it.key.action == key.action && it.key.control == key.control } == true
        if (key.control == "candidate_grid_background") return
        // Keep full 0..50dp touch bounds for Chinese header candidates & expand button, while shifting
        // their visual box below the 14dp compact pinyin strip (`14dp..50dp` = `36dp` clean visual box)
        if (Panels.isChinese(panel) && state.composition.active && state.voiceStatus.isEmpty() &&
            bounds.top == 0f && bounds.bottom == layout.headerHeight &&
            (key.gesture == Gesture.StripScroll || key.control == "expand" || key.control == "mode_icon" || key.action == KeyboardAction.Clear)
        ) {
            bounds.top = layout.preeditHeight
        }
        if (key.control == "one_handed_expand") {
            canvas.save()
            val cx = bounds.centerX()
            val cy = bounds.centerY()
            val pillR = 18 * dp
            paint.color = if (down) pressed else controlSurface
            canvas.drawCircle(cx, cy, pillR, paint)
            drawOneHandedExpandIcon(canvas, cx, cy, leftDock = state.settings.oneHanded == OneHandedMode.Left, foreground)
            canvas.restore()
            return
        }

        if (key.control == "voice_panel_primary" || key.control == "voice_panel_cancel" || key.control == "voice_panel_back") {
            canvas.save()
            bounds.inset(3 * dp, 3 * dp)
            val r = 15 * dp
            paint.color = shadow
            canvas.drawRoundRect(bounds.left, bounds.top + 1.2f * dp, bounds.right, bounds.bottom + 1.2f * dp, r, r, paint)
            if (key.control == "voice_panel_primary") {
                val base = when {
                    state.voiceRecording -> voiceSurface
                    state.voiceError -> returnSurface
                    else -> returnSurface
                }
                paint.color = if (down) returnPressed else base
                canvas.drawRoundRect(bounds, r, r, paint)
                val primaryText = when {
                    state.voiceRecording -> "■  说完了"
                    state.voiceError -> "重新开始"
                    state.voiceStatus.contains("识别") -> "正在识别…"
                    else -> "说完了"
                }
                drawLabel(canvas, primaryText, bounds, 17f, Color.WHITE, bold = true, shrink = true)
            } else {
                paint.color = if (down) pressed else controlSurface
                canvas.drawRoundRect(bounds, r, r, paint)
                drawLabel(canvas, key.label, bounds, 16f, foreground, bold = true, shrink = true)
            }
            canvas.restore()
            return
        }

        val functionKey = key.gesture == Gesture.SideScroll || key.action == KeyboardAction.Backspace ||
            key.action == KeyboardAction.Clear || key.action == KeyboardAction.Voice ||
            key.action == KeyboardAction.Return || key.action is KeyboardAction.Switch ||
            key.action == KeyboardAction.Pinyin('\'') || key.control == "shift" || key.control.startsWith("tab")
        val primaryReturn = key.action == KeyboardAction.Enter && key.label != "换行"
        canvas.save()
        key.clip?.let { canvas.clipRect(it) }
        if (!key.plain) {
            val insetX = if (key.control == "phrase_item") 2 * dp else keyInsetX
            val insetY = if (key.control == "phrase_item") 2 * dp else keyInsetY
            bounds.inset(insetX, insetY)
            val radius = theme.keyRadiusDp * dp
            paint.color = shadow
            canvas.drawRoundRect(
                bounds.left,
                bounds.top + theme.keyElevationDp * dp,
                bounds.right,
                bounds.bottom + theme.keyElevationDp * dp,
                radius,
                radius,
                paint,
            )
            paint.color = when {
                key.action == KeyboardAction.Voice && state.voiceRecording -> voiceSurface
                primaryReturn -> if (down) returnPressed else returnSurface
                down -> pressed
                key.gesture == Gesture.SideScroll && key.accent -> accentPill
                key.showingFinals && key.hint.isEmpty() -> if (dark) 0xff333740.toInt() else 0xffe3e6eb.toInt()
                key.mutedText -> hintSurface
                key.accent && functionKey -> surface
                functionKey || key.action == KeyboardAction.Enter -> controlSurface
                else -> surface
            }
            canvas.drawRoundRect(bounds, radius, radius, paint)
        } else {
            when {
                key.control == "clipboard_paste" -> {
                    paint.color = if (down) pressed else surface
                    canvas.drawRoundRect(bounds.left, bounds.top, bounds.right + 22 * dp, bounds.bottom, 13 * dp, 13 * dp, paint)
                }
                down || key.accent -> {
                    val vInset = when {
                        bounds.height() >= 40 * dp -> 7 * dp
                        bounds.height() >= 32 * dp -> 3 * dp
                        else -> 4 * dp
                    }
                    bounds.inset(3 * dp, vInset)
                    paint.color = if (down) pressed else if (key.action is KeyboardAction.Select || key.action is KeyboardAction.SelectPrediction || key.control == "tool_one_handed") accentPill else selected
                    canvas.drawRoundRect(bounds, 8 * dp, 8 * dp, paint)
                }
            }
            if (key.gesture == Gesture.StripScroll && !key.accent && !down) {
                paint.color = candidateDivider
                val cy = bounds.centerY()
                canvas.drawRect(bounds.right - 0.7f * dp, cy - 6.5f * dp, bounds.right, cy + 6.5f * dp, paint)
            }
            if (key.control == "expand" || key.control == "clear_predictions" || key.action == KeyboardAction.Clear) {
                paint.color = candidateDivider
                val cy = bounds.centerY()
                canvas.drawRect(bounds.left, cy - 8 * dp, bounds.left + 0.7f * dp, cy + 8 * dp, paint)
            }
        }

        // Subtle Nova-style warm orange underline on typo-rescued candidates (e.g. `gaun` -> `馆`)
        if (key.typoHighlight && key.action is KeyboardAction.Select) {
            paint.color = typoOrange
            canvas.drawRoundRect(
                bounds.left + 10 * dp,
                bounds.bottom - 2.2f * dp,
                bounds.right - 10 * dp,
                bounds.bottom - 0.6f * dp,
                dp,
                dp,
                paint,
            )
        }

        val color = when {
            primaryReturn -> Color.WHITE
            key.plain && state.voiceStatus.isNotEmpty() -> Color.WHITE
            key.mutedText -> muted
            key.gesture == Gesture.SideScroll && key.accent -> accent
            key.plain && key.accent && (key.action is KeyboardAction.Select || key.action is KeyboardAction.SelectPrediction || key.control == "clipboard_paste") -> accent
            else -> foreground
        }
        if (key.showingFinals) {
            drawWholeFinal(canvas, key, bounds)
        } else if (key.control == "group_letter") {
            val show = state.settings.chineseMode.isShuangpin14 && state.settings.shuangpinHints
            val split = if (show) bounds.bottom - minOf(17 * dp, bounds.height() * .37f) else bounds.bottom
            val cell = bounds.width() / key.label.length
            val top = bounds.top + if (show) 7 * dp else 0f
            val fontSize = minOf(17f, (split - top) * .95f / dp, activeArea().width() / (14 * dp) - 3f)
            key.label.forEachIndexed { index, letter ->
                val left = bounds.left + index * cell
                labelBounds.set(left - 1.5f * dp, top, left + cell + 1.5f * dp, split)
                drawLabel(canvas, letter.toString(), labelBounds, fontSize, foreground, main = true, shrink = true)
            }
            labelBounds.set(bounds.left, split, bounds.right, bounds.bottom)
            drawFinals(canvas, key, key.hint, labelBounds, minOf(12f * dp, labelBounds.height() * .85f))
        } else if (key.control == "sp_letter") {
            val height = minOf(bounds.height() * .26f, 12f * dp)
            val top = bounds.top + height
            val split = bounds.bottom - height
            val stacked = key.cornerHint.isEmpty() && key.hint.length > 4 && ' ' in key.hint
            val size = minOf(10f * dp, height * .87f)
            if (stacked) {
                labelBounds.set(bounds.left, bounds.top, bounds.right, top)
                drawFinals(canvas, key, key.hint.substringBefore(' '), labelBounds, size)
            }
            labelBounds.set(bounds.left - 2 * dp, top, bounds.right + 2 * dp, split)
            drawLabel(canvas, key.label, labelBounds, minOf(17f, (split - top) * .9f / dp), foreground, main = true, shrink = true)
            labelBounds.set(bounds.left, split, bounds.right, bounds.bottom)
            drawFinals(canvas, key, if (stacked) key.hint.substringAfter(' ') else key.hint, labelBounds, size)
        } else if (key.hint.isEmpty()) {
            when {
                key.action == KeyboardAction.Voice -> {
                    if (state.voiceRecording && (!key.plain || state.voiceStatus.isNotEmpty())) {
                        paint.color = Color.WHITE
                        val half = 5.5f * dp
                        canvas.drawRoundRect(
                            bounds.centerX() - half,
                            bounds.centerY() - half,
                            bounds.centerX() + half,
                            bounds.centerY() + half,
                            2 * dp,
                            2 * dp,
                            paint,
                        )
                    } else drawMicrophone(canvas, bounds, if (key.plain) 0.82f else 1f)
                }
                key.control == "mode_icon" -> {
                    drawInputModeIcon(canvas, bounds, if (down) accent else muted)
                }
                key.control == "tool_phrases" -> {
                    drawPhrasesIcon(canvas, bounds, if (down) accent else muted)
                }
                key.control == "tool_edit" -> {
                    drawEditCursorIcon(canvas, bounds, if (down) accent else muted)
                }
                key.control == "tool_one_handed" -> {
                    drawOneHandedToolbarIcon(canvas, bounds, state.settings.oneHanded, if (key.accent || down) accent else muted)
                }
                key.plain && key.action == KeyboardAction.OpenSettings -> {
                    drawSettingsIcon(canvas, bounds, if (down) accent else muted)
                }
                key.plain && key.action == KeyboardAction.DismissKeyboard -> {
                    drawDismissKeyboardIcon(canvas, bounds, if (down) accent else muted)
                }
                key.plain && key.control == "expand" -> {
                    drawChevronIcon(canvas, bounds, up = expanded, color = if (down) accent else muted)
                }
                key.action == KeyboardAction.Backspace -> {
                    drawBackspaceIcon(canvas, bounds, foreground)
                }
                else -> {
                    val displayLabel = when {
                        key.gesture == Gesture.SideScroll && key.accent -> "✓ ${key.label}"
                        else -> key.label
                    }
                    val size = when {
                        key.control == "clipboard_paste" -> 12f
                        key.control == "clipboard_dismiss" || key.control == "clear_predictions" -> 14f
                        key.control == "phrase_item" -> 14.5f
                        key.gesture == Gesture.SideScroll -> if (key.mutedText) 13.5f else 14.5f
                        key.plain && (key.action is KeyboardAction.Select || key.action is KeyboardAction.SelectPrediction) && bounds.height() >= 40 * dp -> 18f
                        key.plain && (key.action is KeyboardAction.Select || key.action is KeyboardAction.SelectPrediction) -> 17.5f
                        key.plain -> 16.5f
                        key.action == KeyboardAction.Enter -> 16f
                        key.action == KeyboardAction.Clear ||
                            key.action is KeyboardAction.Switch || key.action == KeyboardAction.Return ||
                            key.action == KeyboardAction.Pinyin('\'') -> 14f
                        key.control.startsWith("tab") -> 14f
                        (panel == Panels.English || panel == Panels.FullPinyin) && isPopupLetter(key) -> 21.5f
                        else -> 18f
                    }
                    if (key.gesture == Gesture.GridScroll && key.action is KeyboardAction.Select) {
                        val candidate = expandedCandidateLayout(displayLabel, key.accent, bounds.width())
                        candidate.paint.color = color
                        canvas.translate(bounds.centerX() - candidate.width / 2f, bounds.centerY() - candidate.height / 2f)
                        candidate.draw(canvas)
                    } else drawLabel(
                        canvas,
                        displayLabel,
                        bounds,
                        size,
                        color,
                        centered = key.control != "phrase_item" && key.control != "clipboard_paste",
                        bold = key.action == KeyboardAction.Enter ||
                            (key.plain && key.accent) ||
                            (key.gesture == Gesture.SideScroll && !key.mutedText),
                        main = key.action is KeyboardAction.Digit ||
                            ((panel == Panels.English || panel == Panels.FullPinyin) && isPopupLetter(key)),
                        shrink = key.action is KeyboardAction.Digit ||
                            (key.action is KeyboardAction.Utility &&
                                (key.action.kind == UtilityKind.Clear || key.action.kind == UtilityKind.Split)) ||
                            ((panel == Panels.English || panel == Panels.FullPinyin) && isPopupLetter(key)) ||
                            key.action == KeyboardAction.Enter || key.action == KeyboardAction.Clear ||
                            key.control.startsWith("tab") || key.gesture == Gesture.SideScroll ||
                            key.action is KeyboardAction.Switch || key.action == KeyboardAction.Pinyin('\''),
                    )
                }
            }
        } else {
            val split = bounds.centerY() + 4 * dp
            val headingTop = if (key.cornerHint.isEmpty()) bounds.top else bounds.top + 7 * dp
            labelBounds.set(bounds.left, headingTop, bounds.right, split)
            drawLabel(canvas, key.label, labelBounds, 18f, color, main = key.action is KeyboardAction.Digit, shrink = true)
            labelBounds.set(bounds.left, split, bounds.right, bounds.bottom)
            drawLabel(canvas, key.hint, labelBounds, 9.8f, muted, shrink = true)
        }
        if ((key.control == "group_letter" || key.control == "sp_letter") && key.cornerHint.isNotEmpty()) {
            text.color = shuangpinInk
            text.textSize = minOf(7f * dp, bounds.height() * .20f)
            text.typeface = Typeface.DEFAULT_BOLD
            canvas.drawText(key.cornerHint, bounds.left + 1.5f * dp, bounds.top + dp - text.ascent(), text)
        } else if (key.cornerHint.isNotEmpty()) {
            text.color = muted
            text.textSize = 9.5f * dp * theme.fontScale
            text.typeface = Typeface.DEFAULT
            val right = bounds.right - 4.5f * dp
            val top = bounds.top + 1.8f * dp
            canvas.drawText(key.cornerHint, right - text.measureText(key.cornerHint), top - text.ascent(), text)
        }
        canvas.restore()
    }

    private fun drawVoicePanel(canvas: Canvas, leftEdge: Float, rightEdge: Float) {
        val availW = (rightEdge - leftEdge).coerceAtLeast(120 * dp)
        val btnH = (66 * dp).coerceAtMost(height * 0.34f)
        val btnTop = ((height - 14 * dp).coerceAtLeast(btnH) - btnH).coerceAtLeast(8 * dp)

        // Compact centered voice status capsule (no top bar text, no verbose subtitle)
        val maxCardW = if (state.voiceError) 276 * dp else 216 * dp
        val cardW = (availW - 56 * dp).coerceIn(156 * dp, maxCardW).coerceAtMost(availW - 24 * dp)
        val cardH = (76 * dp).coerceAtMost((btnTop - 16 * dp).coerceAtLeast(48 * dp))
        val cx = (leftEdge + rightEdge) / 2f
        val cy = btnTop * 0.52f
        val cardLeft = cx - cardW / 2f
        val cardRight = cx + cardW / 2f
        val cardTop = cy - cardH / 2f
        val cardBottom = cy + cardH / 2f

        paint.color = shadow
        canvas.drawRoundRect(cardLeft, cardTop + dp, cardRight, cardBottom + dp, 18 * dp, 18 * dp, paint)
        paint.color = surface
        canvas.drawRoundRect(cardLeft, cardTop, cardRight, cardBottom, 18 * dp, 18 * dp, paint)

        val waveCy = cardTop + cardH * 0.38f
        if (state.voiceRecording) {
            val norm = (state.voiceLevel / 9000f).coerceIn(0.08f, 1f)
            val weights = floatArrayOf(0.32f, 0.54f, 0.78f, 0.96f, 1.0f, 0.94f, 0.76f, 0.52f, 0.30f)
            val barW = 3.2f * dp
            val step = 7.2f * dp
            val startX = cx - (weights.size - 1) * step / 2f
            paint.color = voiceSurface
            for (i in weights.indices) {
                val x = startX + i * step
                val halfH = (2.8f + 10.5f * norm * weights[i]) * dp
                canvas.drawRoundRect(x - barW / 2f, waveCy - halfH, x + barW / 2f, waveCy + halfH, 1.6f * dp, 1.6f * dp, paint)
            }
        } else {
            paint.color = if (state.voiceError) Color.argb(36, Color.red(voiceErrorSurface), Color.green(voiceErrorSurface), Color.blue(voiceErrorSurface)) else accentPill
            canvas.drawCircle(cx, waveCy, 13 * dp, paint)
            iconBounds.set(cx - 9 * dp, waveCy - 9 * dp, cx + 9 * dp, waveCy + 9 * dp)
            drawMicrophone(canvas, iconBounds, 0.72f)
        }

        val conciseStatus = when {
            state.voiceError -> state.voiceStatus
            state.voiceStatus.contains("松开") -> "正在录音 · 松开上屏"
            state.voiceRecording -> "正在录音…"
            else -> state.voiceStatus
        }
        labelBounds.set(cardLeft + 12 * dp, cardTop + cardH * 0.60f, cardRight - 12 * dp, cardBottom - 6 * dp)
        val titleColor = if (state.voiceError) voiceErrorSurface else foreground
        drawLabel(canvas, conciseStatus, labelBounds, 13.5f, titleColor, bold = true, shrink = true)
    }

    private fun drawInputModeIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconFillPaint.color = color
        iconPaint.strokeWidth = 1.5f * dp
        iconBounds.set(cx - 8.5f * dp, cy - 6 * dp, cx + 8.5f * dp, cy + 6 * dp)
        canvas.drawRoundRect(iconBounds, 2.4f * dp, 2.4f * dp, iconPaint)
        val dotR = 0.9f * dp
        for (i in -2..2) {
            canvas.drawCircle(cx + i * 2.8f * dp, cy - 2.6f * dp, dotR, iconFillPaint)
        }
        for (i in -1..1) {
            canvas.drawCircle(cx + i * 3.0f * dp, cy + 0.1f * dp, dotR, iconFillPaint)
        }
        iconPaint.strokeWidth = 1.5f * dp
        canvas.drawLine(cx - 3.8f * dp, cy + 3.1f * dp, cx + 3.8f * dp, cy + 3.1f * dp, iconPaint)
    }

    private fun drawPhrasesIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconPaint.strokeWidth = 1.5f * dp
        iconBounds.set(cx - 7 * dp, cy - 6 * dp, cx + 7 * dp, cy + 4 * dp)
        canvas.drawRoundRect(iconBounds, 3 * dp, 3 * dp, iconPaint)
        canvas.drawLine(cx - 3.8f * dp, cy - 2.2f * dp, cx + 3.8f * dp, cy - 2.2f * dp, iconPaint)
        canvas.drawLine(cx - 3.8f * dp, cy + 0.8f * dp, cx + 1.5f * dp, cy + 0.8f * dp, iconPaint)
        iconPath.reset()
        iconPath.moveTo(cx - 2.5f * dp, cy + 4 * dp)
        iconPath.lineTo(cx - 4.5f * dp, cy + 7 * dp)
        iconPath.lineTo(cx + 0.5f * dp, cy + 4 * dp)
        canvas.drawPath(iconPath, iconPaint)
    }

    private fun drawEditCursorIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconPaint.strokeWidth = 1.55f * dp
        // Crisp iOS I-beam cursor flanked by left/right chevrons (`‹ I ›`)
        canvas.drawLine(cx, cy - 6.5f * dp, cx, cy + 6.5f * dp, iconPaint)
        canvas.drawLine(cx - 2.4f * dp, cy - 6.5f * dp, cx + 2.4f * dp, cy - 6.5f * dp, iconPaint)
        canvas.drawLine(cx - 2.4f * dp, cy + 6.5f * dp, cx + 2.4f * dp, cy + 6.5f * dp, iconPaint)
        iconPath.reset()
        iconPath.moveTo(cx - 4.5f * dp, cy - 3 * dp)
        iconPath.lineTo(cx - 7.5f * dp, cy)
        iconPath.lineTo(cx - 4.5f * dp, cy + 3 * dp)
        iconPath.moveTo(cx + 4.5f * dp, cy - 3 * dp)
        iconPath.lineTo(cx + 7.5f * dp, cy)
        iconPath.lineTo(cx + 4.5f * dp, cy + 3 * dp)
        canvas.drawPath(iconPath, iconPaint)
    }

    private fun drawOneHandedToolbarIcon(canvas: Canvas, bounds: RectF, mode: OneHandedMode, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconFillPaint.color = Color.argb(90, Color.red(color), Color.green(color), Color.blue(color))
        iconPaint.strokeWidth = 1.5f * dp
        iconBounds.set(cx - 7 * dp, cy - 5.5f * dp, cx + 7 * dp, cy + 5.5f * dp)
        canvas.drawRoundRect(iconBounds, 2 * dp, 2 * dp, iconPaint)
        when (mode) {
            OneHandedMode.Left -> {
                iconBounds.set(cx - 5.5f * dp, cy - 4f * dp, cx + 1.5f * dp, cy + 4f * dp)
                canvas.drawRoundRect(iconBounds, 1.2f * dp, 1.2f * dp, iconFillPaint)
            }
            OneHandedMode.Right -> {
                iconBounds.set(cx - 1.5f * dp, cy - 4f * dp, cx + 5.5f * dp, cy + 4f * dp)
                canvas.drawRoundRect(iconBounds, 1.2f * dp, 1.2f * dp, iconFillPaint)
            }
            OneHandedMode.Off -> {
                canvas.drawLine(cx - 2.2f * dp, cy - 5.5f * dp, cx - 2.2f * dp, cy + 5.5f * dp, iconPaint)
            }
        }
    }

    private fun drawOneHandedExpandIcon(canvas: Canvas, cx: Float, cy: Float, leftDock: Boolean, color: Int) {
        iconPaint.color = color
        iconPaint.strokeWidth = 1.8f * dp
        val dir = if (leftDock) 1f else -1f
        iconPath.reset()
        iconPath.moveTo(cx - 2.5f * dp * dir, cy - 5 * dp)
        iconPath.lineTo(cx + 2.5f * dp * dir, cy)
        iconPath.lineTo(cx - 2.5f * dp * dir, cy + 5 * dp)
        canvas.drawPath(iconPath, iconPaint)
    }

    private fun drawMicrophone(canvas: Canvas, bounds: RectF, scale: Float = 1f) {
        val x = bounds.centerX()
        val y = bounds.centerY()
        iconPaint.color = if (scale < 1f) muted else foreground
        iconPaint.strokeWidth = 1.6f * dp
        iconBounds.set(x - 3.2f * dp * scale, y - 9 * dp * scale, x + 3.2f * dp * scale, y + dp * scale)
        canvas.drawRoundRect(iconBounds, 3.2f * dp * scale, 3.2f * dp * scale, iconPaint)
        iconBounds.set(x - 6 * dp * scale, y - 5 * dp * scale, x + 6 * dp * scale, y + 7 * dp * scale)
        canvas.drawArc(iconBounds, 0f, 180f, false, iconPaint)
        canvas.drawLine(x, y + 7 * dp * scale, x, y + 10 * dp * scale, iconPaint)
        canvas.drawLine(x - 3 * dp * scale, y + 10 * dp * scale, x + 3 * dp * scale, y + 10 * dp * scale, iconPaint)
    }

    private fun drawSettingsIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconPaint.strokeWidth = 1.55f * dp
        val halfW = 7f * dp
        val ys = floatArrayOf(cy - 4.6f * dp, cy, cy + 4.6f * dp)
        val knobXs = floatArrayOf(cx - 2.2f * dp, cx + 2.6f * dp, cx - 0.8f * dp)
        val r = 1.85f * dp
        for (i in 0..2) {
            val y = ys[i]
            val kx = knobXs[i]
            canvas.drawLine(cx - halfW, y, kx - r, y, iconPaint)
            canvas.drawLine(kx + r, y, cx + halfW, y, iconPaint)
            canvas.drawCircle(kx, y, r, iconPaint)
        }
    }

    private fun drawDismissKeyboardIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconPaint.strokeWidth = 1.55f * dp
        iconBounds.set(cx - 7f * dp, cy - 6f * dp, cx + 7f * dp, cy + 1.2f * dp)
        canvas.drawRoundRect(iconBounds, 2 * dp, 2 * dp, iconPaint)
        canvas.drawLine(cx - 3.2f * dp, cy - 1.2f * dp, cx + 3.2f * dp, cy - 1.2f * dp, iconPaint)
        iconPath.reset()
        iconPath.moveTo(cx - 3.2f * dp, cy + 4.4f * dp)
        iconPath.lineTo(cx, cy + 7.2f * dp)
        iconPath.lineTo(cx + 3.2f * dp, cy + 4.4f * dp)
        canvas.drawPath(iconPath, iconPaint)
    }

    private fun drawChevronIcon(canvas: Canvas, bounds: RectF, up: Boolean, color: Int, scale: Float = 1f) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        val dx = 4.6f * dp * scale
        val dy = 2.5f * dp * scale
        iconPaint.color = color
        iconPaint.strokeWidth = 1.7f * dp * scale.coerceAtLeast(0.8f)
        iconPath.reset()
        if (up) {
            iconPath.moveTo(cx - dx, cy + dy)
            iconPath.lineTo(cx, cy - dy)
            iconPath.lineTo(cx + dx, cy + dy)
        } else {
            iconPath.moveTo(cx - dx, cy - dy)
            iconPath.lineTo(cx, cy + dy)
            iconPath.lineTo(cx + dx, cy - dy)
        }
        canvas.drawPath(iconPath, iconPaint)
    }

    private fun drawBackspaceIcon(canvas: Canvas, bounds: RectF, color: Int) {
        val cx = bounds.centerX()
        val cy = bounds.centerY()
        iconPaint.color = color
        iconPaint.strokeWidth = 1.6f * dp
        val left = cx - 9.2f * dp
        val tip = cx - 4.2f * dp
        val right = cx + 8.8f * dp
        val halfH = 6.0f * dp
        iconPath.reset()
        iconPath.moveTo(left, cy)
        iconPath.lineTo(tip, cy - halfH)
        iconPath.lineTo(right, cy - halfH)
        iconPath.lineTo(right, cy + halfH)
        iconPath.lineTo(tip, cy + halfH)
        iconPath.close()
        canvas.drawPath(iconPath, iconPaint)
        val xCenter = cx + 2.0f * dp
        val xHalf = 2.5f * dp
        canvas.drawLine(xCenter - xHalf, cy - xHalf, xCenter + xHalf, cy + xHalf, iconPaint)
        canvas.drawLine(xCenter + xHalf, cy - xHalf, xCenter - xHalf, cy + xHalf, iconPaint)
    }

    private fun expandedCandidatePaint(bold: Boolean) = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textSize = 18 * dp * theme.fontScale
        typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
    }

    private fun expandedCandidateLayout(label: String, bold: Boolean, width: Float): StaticLayout {
        val key = CandidateLayoutKey(label, (width - 12 * dp).toInt().coerceAtLeast(1), bold)
        return candidateLayouts.get(key) ?: StaticLayout.Builder.obtain(
            label, 0, label.length,
            expandedCandidatePaint(bold),
            key.width,
        ).setAlignment(Layout.Alignment.ALIGN_CENTER).apply {
            if (Build.VERSION.SDK_INT >= 28) setUseLineSpacingFromFallbacks(true)
        }.build().also {
            candidateLayouts.put(key, it)
        }
    }

    private fun drawLabel(
        canvas: Canvas,
        label: String,
        bounds: RectF,
        size: Float,
        color: Int,
        centered: Boolean = true,
        bold: Boolean = false,
        main: Boolean = false,
        shrink: Boolean = false,
    ) {
        val pad = if (centered) 6 * dp else 12 * dp
        val availWidth = (bounds.width() - pad).coerceAtLeast(0f)
        text.color = color
        text.textSize = size * dp * theme.fontScale
        text.typeface = if (main) mainFace else if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        val measured = text.measureText(label)
        if (shrink && measured > availWidth && measured > 0f) text.textSize *= availWidth / measured
        val displayed = if (measured <= availWidth || shrink) label else TextUtils.ellipsize(label, text, availWidth, TextUtils.TruncateAt.END).toString()
        val finalWidth = if (displayed == label && !shrink) measured else text.measureText(displayed)
        val x = if (centered) bounds.centerX() - finalWidth / 2 else bounds.left + 8 * dp
        canvas.drawText(displayed, x, bounds.centerY() - (text.ascent() + text.descent()) / 2, text)
    }

    private fun isHoldableVoiceKey(key: Key?): Boolean =
        key?.action == KeyboardAction.Voice && key.control != "voice_panel_back"

    private fun keyAt(x: Float, y: Float): Key? {
        val cell = keys.firstOrNull { it.bounds.contains(x, y) && it.clip?.contains(x, y) != false }
        if (panel != Panels.English && (panel != Panels.FullPinyin || state.settings.chineseMode.isFourteen)) return cell
        if (cell != null) {
            if (!isPopupLetter(cell)) return cell
            val bounds = cell.bounds
            if (abs(x - bounds.centerX()) <= bounds.width() / 2 - keyInsetX &&
                abs(y - bounds.centerY()) <= bounds.height() / 2 - keyInsetY) return cell
        } else {
            // The staggered middle row has empty half keys. Exclude function
            // slots on the bottom letter row and the one-handed gutter.
            if (!activeArea().contains(x, y) || y < layout.headerHeight) return null
            val z = keys.firstOrNull { it.label.equals("z", true) && isPopupLetter(it) } ?: return null
            if (y >= z.bounds.top && (y >= z.bounds.bottom || x < z.bounds.left ||
                    x >= z.bounds.left + 7 * z.bounds.width())) return null
        }
        var nearest = cell
        var best = Float.POSITIVE_INFINITY
        for (key in keys) {
            if (!isPopupLetter(key)) continue
            val dx = x - key.bounds.centerX()
            val dy = y - key.bounds.centerY()
            val distance = dx * dx + dy * dy
            if (distance < best) {
                best = distance
                nearest = key
            }
        }
        return nearest
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val index = event.actionIndex
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val x = event.getX(index)
                val y = event.getY(index)
                if (press == null && modeMenu.isEmpty() && notice.isNotEmpty() && noticeBounds().contains(x, y)) {
                    clearNotice.run()
                    return true // No press is created. MOVE and UP cannot fall through after dismissal.
                }
                if (press?.choices?.isNotEmpty() == true || press?.key?.control == "mode_choice") {
                    cancelPress()
                    modeMenu = emptyList()
                    return true
                }
                if (modeMenu.isNotEmpty()) {
                    val item = modeMenu.firstOrNull { it.bounds.contains(x, y) }
                    if (item == null) modeMenu = emptyList()
                    else press = Press(event.getPointerId(index), item, x, y, state.sessionId)
                    invalidate()
                    return true
                }
                val key = keyAt(x, y)
                if (press?.key?.control == "tool_edit" || (key?.control == "tool_edit" && event.pointerCount > 1)) {
                    cancelPress()
                    return true
                }
                if (isHoldableVoiceKey(press?.key) || press?.heldSpaceVoice == true) {
                    if (key == null || (key.action == null && key.control.isEmpty())) return true
                    cancelPress()
                } else {
                    finishPress()
                }
                if (modeMenu.isNotEmpty()) return true
                stopFling()
                if (key != null && (key.action != null || key.control.isNotEmpty() || key.gesture == Gesture.SideScroll)) {
                    notice = ""
                    press = Press(event.getPointerId(index), key, x, y, state.sessionId)
                    if (key.control == "tool_edit") {
                        val active = press!!
                        postDelayed(editHold, 350)
                        active.moveCaret = beginCursorDrag()
                    }
                    if (supportsChoices(key)) press?.mixedPosition = captureMixedPosition()
                    if (key.action is KeyboardAction.Select && (Panels.isChinese(panel) || panel == Panels.English)) {
                        press?.candidatePosition = captureCandidatePosition?.invoke()
                    }
                    repeatCount = 0
                    if (isScrollGesture(key.gesture)) {
                        velocityTracker?.recycle()
                        velocityTracker = VelocityTracker.obtain().also { it.addMovement(event) }
                    }
                    if (key.action != null || (key.control.isNotEmpty() && key.control != "candidate_grid_background")) haptic()
                    if (isHoldableVoiceKey(key)) {
                        onAction(KeyboardAction.VoiceDown)
                        postDelayed(voiceHold, 220)
                    }
                    if (key.gesture == Gesture.Cursor && !state.privateInput && !state.composition.active && state.voiceStatus.isEmpty()) {
                        postDelayed(spaceVoiceHold, 240)
                    }
                    if (key.gesture == Gesture.Backspace) postDelayed(repeat, 320)
                    if (key.action is KeyboardAction.Select) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
                    if ((key.secondaryAction != null || supportsChoices(key)) && key.gesture == Gesture.Tap) postDelayed(secondaryHold, 340)
                }
                invalidate()
            }
            MotionEvent.ACTION_MOVE -> {
                val active = press ?: return true
                velocityTracker?.addMovement(event)
                val pointer = event.findPointerIndex(active.id)
                if (pointer >= 0) move(active, event.getX(pointer), event.getY(pointer))
            }
            MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_UP -> {
                val active = press
                if (active != null && active.id == event.getPointerId(index)) {
                    velocityTracker?.addMovement(event)
                    move(active, event.getX(index), event.getY(index))
                    maybeStartFling(active)
                    finishPress()
                }
            }
            MotionEvent.ACTION_CANCEL -> {
                finishInputView()
            }
        }
        return true
    }

    private fun isScrollGesture(gesture: Gesture) =
        gesture == Gesture.SideScroll || gesture == Gesture.StripScroll || gesture == Gesture.GridScroll

    private fun move(active: Press, x: Float, y: Float) {
        val dx = x - active.x
        val dy = y - active.y
        if (active.key.control == "tool_edit") {
            if (!active.consumed) {
                if (!active.key.bounds.contains(x, y)) cancelPress() else active.lastX = x
            } else {
                val steps = ((x - active.lastX) / (13 * dp)).toInt()
                if (steps != 0) {
                    active.lastX += steps * 13 * dp
                    if (active.moveCaret?.invoke(steps) != true) active.moveCaret = null
                }
            }
            return
        }
        if (active.choices.isNotEmpty()) {
            active.selected = if (active.blocked) null
            else if (active.key.control == "group_letter") active.choices.firstOrNull { it.bounds.contains(x, y) }
            else if (abs(dx) < 9 * dp && active.key.bounds.contains(x, y)) {
                defaultChoice(active)
            } else active.choices.firstOrNull {
                x >= it.bounds.left && x < it.bounds.right && y >= it.bounds.top && y <= active.key.bounds.bottom
            }
            invalidate()
            return
        }
        if (active.key.control == "mode_choice" || active.key.control == "mode_icon") {
            active.leftBounds = !active.key.bounds.contains(x, y)
            invalidate()
            return
        }
        if (isHoldableVoiceKey(active.key) || active.heldSpaceVoice) {
            val swipeLeft = dx < -24 * dp && abs(dx) > abs(dy)
            val swipeUp = active.heldSpaceVoice && dy < -32 * dp && abs(dy) > abs(dx)
            if (!active.consumed && (swipeLeft || swipeUp)) {
                active.consumed = true
                removeCallbacks(voiceHold)
                removeCallbacks(spaceVoiceHold)
                onAction(KeyboardAction.VoiceCancel)
            }
            return
        }
        // Swipe-up gesture on Tap keys with `secondaryAction` (digits 1..0 / quick symbols)!
        if (active.key.gesture == Gesture.Tap) {
            if (state.settings.chineseMode.isFourteen && active.key.action is KeyboardAction.Pinyin && active.key.label.length == 2 &&
                active.key.label.first().isUpperCase()) {
                active.preciseLetter = if (abs(dx) >= 18 * dp && abs(dx) > abs(dy) * 1.3f) {
                    active.key.label[if (dx < 0) 0 else 1].lowercaseChar()
                } else null
                if (active.preciseLetter != null) {
                    removeCallbacks(secondaryHold)
                    active.leftBounds = false
                    return
                }
            }
            if (active.key.secondaryAction != null && !active.consumed) {
                val swipeUp = dy < -20 * dp && abs(dy) > abs(dx) * 1.15f
                if (active.swipedUpSecondary != swipeUp) {
                    active.swipedUpSecondary = swipeUp
                    if (swipeUp) {
                        removeCallbacks(secondaryHold)
                        if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.CLOCK_TICK)
                    }
                    invalidate()
                }
                if (swipeUp) {
                    active.leftBounds = false
                    return
                }
            }
            val margin = maxOf(14 * dp, active.key.bounds.height() * 0.45f)
            val inside = x >= active.key.bounds.left - margin &&
                x <= active.key.bounds.right + margin &&
                y >= active.key.bounds.top - margin &&
                y <= active.key.bounds.bottom + margin
            if (active.leftBounds != !inside) {
                active.leftBounds = !inside
                if (active.leftBounds) removeCallbacks(secondaryHold)
                invalidate()
            }
            return
        }
        // Axis-specific scroll slop: vertical thumb roll during a tap on horizontal StripScroll (or
        // horizontal roll on vertical SideScroll/GridScroll) must NEVER swallow candidate selection!
        val scrollThreshold = maxOf(slop.toFloat(), 11f * dp)
        when (active.key.gesture) {
            Gesture.StripScroll -> {
                if (!active.dragged) {
                    val outY = y < -18f * dp || y > active.key.bounds.bottom + 22f * dp
                    if (active.leftBounds != outY) {
                        active.leftBounds = outY
                        if (outY) removeCallbacks(longPress)
                        invalidate()
                    }
                    if (abs(dx) <= scrollThreshold) return
                }
            }
            Gesture.SideScroll, Gesture.GridScroll -> {
                if (!active.dragged) {
                    val outX = x < active.key.bounds.left - 24f * dp || x > active.key.bounds.right + 24f * dp
                    if (active.leftBounds != outX) {
                        active.leftBounds = outX
                        if (outX) removeCallbacks(longPress)
                        invalidate()
                    }
                    if (abs(dy) <= scrollThreshold) return
                }
            }
            else -> if (abs(dx) <= slop && abs(dy) <= slop && !active.dragged) return
        }
        active.dragged = true
        active.leftBounds = false
        removeCallbacks(repeat)
        removeCallbacks(longPress)
        removeCallbacks(secondaryHold)
        removeCallbacks(spaceVoiceHold)
        var needsRebuild = false
        when (active.key.gesture) {
            Gesture.Cursor -> {
                val steps = ((x - active.lastX) / (13 * dp)).toInt()
                if (steps != 0) {
                    active.lastX += steps * 13 * dp
                    if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.CLOCK_TICK)
                    onAction(KeyboardAction.Cursor(steps))
                }
            }
            Gesture.Backspace -> if (!active.consumed && dx < -24 * dp && abs(dx) > abs(dy)) {
                active.consumed = true
                onAction(KeyboardAction.Clear)
            }
            Gesture.SideScroll -> {
                val next = (sideOffset - y + active.lastY).coerceIn(0f, layout.sideLimit)
                if (next != sideOffset) {
                    sideOffset = next
                    needsRebuild = true
                }
            }
            Gesture.StripScroll -> {
                val next = (stripOffset - x + active.lastX).coerceIn(0f, layout.stripLimit)
                if (next != stripOffset) {
                    stripOffset = next
                    needsRebuild = true
                }
            }
            Gesture.GridScroll -> {
                val next = (gridOffset - y + active.lastY).coerceIn(0f, layout.gridLimit)
                if (next != gridOffset) {
                    gridOffset = next
                    needsRebuild = true
                }
            }
            Gesture.Tap -> Unit
        }
        if (active.key.gesture != Gesture.Cursor) active.lastX = x
        active.lastY = y
        if (needsRebuild) rebuild()
    }

    private fun supportsChoices(key: Key) = !state.privateInput && state.allowChinese && Panels.isChinese(panel) &&
        (key.action is KeyboardAction.Digit || (key.action as? KeyboardAction.Pinyin)?.letter?.isLetter() == true)

    private fun defaultChoice(active: Press) = active.choices.firstOrNull { it.action == active.key.secondaryAction }
        ?: active.choices.minByOrNull { kotlin.math.abs(it.bounds.centerX() - active.x) }

    private fun triggerSecondaryHold() {
        val active = press ?: return
        if (active.dragged || active.consumed || active.leftBounds || active.preciseLetter != null || active.swipedUpSecondary) return
        if (supportsChoices(active.key)) {
            if (active.mixedPosition?.isCurrent() == false) {
                cancelPress()
                return
            }
            if (press !== active) return
            active.choices = layout.holdChoices(active.key, activeArea())
            active.blocked = !state.decoding && !state.composition.canMix(state.settings.chineseMode)
            active.selected = if (active.blocked || active.key.control == "group_letter") null else defaultChoice(active)
            if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.LONG_PRESS)
            invalidate()
            return
        }
        val sec = active.key.secondaryAction ?: return
        active.consumed = true
        if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.LONG_PRESS)
        onAction(sec)
        invalidate()
    }

    private fun maybeStartFling(active: Press) {
        val tracker = velocityTracker ?: return
        if (!active.dragged || !isScrollGesture(active.key.gesture)) {
            recycleTracker()
            return
        }
        tracker.computeCurrentVelocity(1000, maxFlingVelocity.toFloat())
        val vx = tracker.getXVelocity(active.id).roundToInt()
        val vy = tracker.getYVelocity(active.id).roundToInt()
        recycleTracker()
        when (active.key.gesture) {
            Gesture.StripScroll -> if (abs(vx) >= minFlingVelocity && layout.stripLimit > 0f) {
                flingGesture = Gesture.StripScroll
                scroller.fling(stripOffset.roundToInt(), 0, -vx, 0, 0, layout.stripLimit.roundToInt(), 0, 0)
                postOnAnimation(flingStep)
            }
            Gesture.SideScroll -> if (abs(vy) >= minFlingVelocity && layout.sideLimit > 0f) {
                flingGesture = Gesture.SideScroll
                scroller.fling(0, sideOffset.roundToInt(), 0, -vy, 0, 0, 0, layout.sideLimit.roundToInt())
                postOnAnimation(flingStep)
            }
            Gesture.GridScroll -> if (abs(vy) >= minFlingVelocity && layout.gridLimit > 0f) {
                flingGesture = Gesture.GridScroll
                scroller.fling(0, gridOffset.roundToInt(), 0, -vy, 0, 0, 0, layout.gridLimit.roundToInt())
                postOnAnimation(flingStep)
            }
            else -> Unit
        }
    }

    private fun stepFling() {
        val gesture = flingGesture ?: return
        if (!scroller.computeScrollOffset()) {
            flingGesture = null
            return
        }
        when (gesture) {
            Gesture.StripScroll -> stripOffset = scroller.currX.toFloat().coerceIn(0f, layout.stripLimit)
            Gesture.SideScroll -> sideOffset = scroller.currY.toFloat().coerceIn(0f, layout.sideLimit)
            Gesture.GridScroll -> gridOffset = scroller.currY.toFloat().coerceIn(0f, layout.gridLimit)
            else -> Unit
        }
        rebuild()
        if (!scroller.isFinished) postOnAnimation(flingStep)
        else flingGesture = null
    }

    private fun stopFling() {
        flingGesture = null
        removeCallbacks(flingStep)
        if (!scroller.isFinished) scroller.abortAnimation()
    }

    private fun recycleTracker() {
        velocityTracker?.recycle()
        velocityTracker = null
    }

    private fun finishPress() {
        val active = press ?: return
        recycleTracker()
        cancelPress(cancelVoice = false)
        if (active.session != state.sessionId || active.candidatePosition?.invoke() == false) return
        if (active.choices.isNotEmpty()) {
            if (active.blocked) showNotice("请先补全拼音或选词")
            else active.selected?.let { onAction(KeyboardAction.Mixed(it.label, active.mixedPosition)) }
            return
        }
        if (active.key.control == "mode_choice") {
            modeMenu = emptyList()
            if (!active.leftBounds) active.key.action?.let(onAction)
            return
        }
        if (active.heldSpaceVoice) {
            if (!active.consumed) onAction(KeyboardAction.VoiceRelease)
            return
        }
        if (isHoldableVoiceKey(active.key)) {
            if (!active.consumed) onAction(if (active.heldVoice) KeyboardAction.VoiceRelease else KeyboardAction.Voice)
            return
        }
        if (!active.consumed) active.preciseLetter?.let {
            performClick()
            onAction(KeyboardAction.Pinyin(it))
            return
        }
        if (active.swipedUpSecondary && !active.consumed && active.key.secondaryAction != null) {
            performClick()
            val secondary = active.key.secondaryAction
            onAction(if (supportsChoices(active.key) && secondary is KeyboardAction.Text) KeyboardAction.Mixed(secondary.value, active.mixedPosition) else secondary)
            return
        }
        if (active.dragged || active.consumed || active.leftBounds) return
        val key = active.key
        if (key.action == null && key.control.isEmpty()) return
        performClick()
        when {
            key.control == "mode_icon" -> {
                modeMenu = layout.modeMenu(key.bounds, activeArea(), state.settings.chineseMode)
                invalidate()
            }
            key.control == "expand" -> {
                expanded = !expanded
                rebuild()
            }
            key.control == "shift" -> {
                val now = SystemClock.uptimeMillis()
                shift = when {
                    shift == Shift.Caps -> Shift.Lower
                    lastShift >= 0 && now - lastShift <= 300 -> Shift.Caps
                    shift == Shift.Once -> Shift.Lower
                    else -> Shift.Once
                }
                lastShift = if (shift == Shift.Once) now else -1
                rebuild()
            }
            key.control.startsWith("tab") -> {
                selectedSymbolTab = key.control.last().digitToInt()
                rebuild()
            }
            key.action != null -> {
                if (key.action is KeyboardAction.Select) {
                    val consumed = key.action.candidate.consumedUnits
                    val code = state.composition.preedit.replace("'", "")
                    selectedSuffix = if (consumed != null && consumed in 1 until code.length) code.drop(consumed) else null
                }
                val finishSelection = key.action is KeyboardAction.Select && selectedSuffix == null
                if (expanded && finishSelection && !state.settings.chineseMode.isFourteen) {
                    expanded = false
                    rebuild()
                }
                onAction(key.action)
                if (shift == Shift.Once && isPopupLetter(key)) {
                    shift = Shift.Lower
                    lastShift = -1
                    rebuild()
                } else if (key.action is KeyboardAction.Select) {
                    rebuild()
                }
            }
        }
    }

    private fun isEnglishLetter(key: Key) =
        (key.action as? KeyboardAction.Text)?.value?.singleOrNull()?.isLetter() == true

    private fun isPopupLetter(key: Key) =
        isEnglishLetter(key) || (key.action as? KeyboardAction.Pinyin)?.letter?.isLetter() == true

    private fun repeatBackspace() {
        val active = press ?: return
        if (active.dragged) return
        active.consumed = true
        repeatCount++
        onAction(KeyboardAction.Backspace)
        postDelayed(repeat, if (repeatCount >= 8) 28 else 55)
    }

    private fun openCandidateMenu() {
        val active = press ?: return
        val candidate = (active.key.action as? KeyboardAction.Select)?.candidate ?: return
        if (active.dragged || !isAttachedToWindow) return
        active.consumed = true
        popup?.dismiss()
        popup = PopupMenu(context, this).apply {
            menu.add(if (candidate.pinned) "取消置顶" else "置顶").setOnMenuItemClickListener {
                onAction(KeyboardAction.Pin(candidate))
                true
            }
            menu.add("删词屏蔽").setOnMenuItemClickListener {
                onAction(KeyboardAction.Block(candidate))
                true
            }
            setOnDismissListener { popup = null }
            show()
        }
    }

    private fun haptic() {
        if (!state.settings.haptics) return
        val duration = state.settings.hapticDurationMillis
        if (duration > 0) {
            if (!customTapAllowed() || vibrateTap(duration)) return
        }
        val feedback = when (state.settings.hapticStrength) {
            1 -> HapticFeedbackConstants.CLOCK_TICK
            3 -> HapticFeedbackConstants.LONG_PRESS
            else -> HapticFeedbackConstants.KEYBOARD_TAP
        }
        systemHaptic(feedback)
    }

    private fun customTapAllowed(): Boolean {
        if (!isHapticFeedbackEnabled) return false
        return if (observerRegistered) {
            cachedSystemHapticAllowed ?: readSystemHapticAllowed().also { cachedSystemHapticAllowed = it }
        } else {
            readSystemHapticAllowed()
        }
    }

    @Suppress("DEPRECATION")
    private fun readSystemHapticAllowed(): Boolean = try {
        val resolver = context.contentResolver
        Settings.System.getInt(resolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 1) != 0 &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM ||
                Settings.System.getInt(resolver, KEYBOARD_VIBRATION_SETTING, 1) != 0)
    } catch (_: RuntimeException) {
        false
    }

    @Suppress("DEPRECATION")
    @android.annotation.SuppressLint("MissingPermission")
    private fun vibrateTap(duration: Int): Boolean {
        return try {
            val vibrator = touchVibrator ?: return false
            if (!vibrator.hasVibrator()) return false
            vibrator.vibrate(
                VibrationEffect.createOneShot(duration.coerceIn(1, 50).toLong(), VibrationEffect.DEFAULT_AMPLITUDE),
                vibrationAttributes,
            )
            true
        } catch (_: RuntimeException) {
            false
        }
    }

    private fun systemHaptic(feedback: Int) {
        try {
            performHapticFeedback(feedback)
        } catch (_: RuntimeException) {
            Unit
        }
    }

    private fun cancelPress(cancelVoice: Boolean = true) {
        removeCallbacks(editHold)
        val active = press
        press = null
        removeCallbacks(voiceHold)
        removeCallbacks(spaceVoiceHold)
        if (cancelVoice && active != null && (isHoldableVoiceKey(active.key) || active.heldSpaceVoice) && !active.consumed) {
            onAction(KeyboardAction.VoiceCancel)
        }
        removeCallbacks(repeat)
        removeCallbacks(longPress)
        removeCallbacks(secondaryHold)
        invalidate()
    }

    override fun finishInputView() {
        clearInteraction()
        rebuild()
    }

    private fun clearInteraction() {
        selectedSuffix = null
        removeCallbacks(clearNotice)
        notice = ""
        modeMenu = emptyList()
        expanded = false
        gridOffset = 0f
        stripOffset = 0f
        sideOffset = 0f
        stopFling()
        recycleTracker()
        cancelPress()
        popup?.dismiss()
    }

    override fun onDetachedFromWindow() {
        unregisterHapticObserver()
        finishInputView()
        super.onDetachedFromWindow()
    }
}
