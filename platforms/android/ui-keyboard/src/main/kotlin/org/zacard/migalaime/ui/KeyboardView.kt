package org.zacard.migalaime.ui

import android.content.Context
import android.content.res.Configuration
import android.database.ContentObserver
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.media.AudioAttributes
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.text.TextPaint
import android.text.TextUtils
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.widget.OverScroller
import android.widget.PopupMenu
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.ImeThemeTokens
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardPanelProvider
import org.zacard.migalaime.spi.KeyboardPanelView
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import kotlin.math.abs
import kotlin.math.roundToInt

// AOSP 15 declares this System setting @Readable. The field itself is outside the public SDK.
internal const val KEYBOARD_VIBRATION_SETTING = "keyboard_vibration_enabled"

fun keyboardTheme(context: Context): ImeThemeTokens {
    val dark = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    return if (dark) ImeThemeTokens("#2C2C2E", "#FFFFFF", "#409CFF", 5f, 1f, 1f, "#171719")
    else ImeThemeTokens("#D1D5DB", "#111114", "#0066D6", 5f, 1f, 1f, "#8D939C")
}

fun defaultKeyboardPanels(): List<KeyboardPanelProvider> =
    listOf(Panels.Chinese, Panels.FullPinyin, Panels.English, Panels.Number, Panels.Symbols).map { StandardPanel(it) }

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
    private val layout = KeyboardLayout(dp)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.65f * dp
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val iconBounds = RectF()
    private val text = TextPaint(Paint.ANTI_ALIAS_FLAG)
    private val labelBounds = RectF()
    private val keyBounds = RectF()
    private val foreground = Color.parseColor(theme.foreground)
    private val accent = Color.parseColor(theme.accent)
    private val dark = Color.red(foreground) > 128
    private val surface = Color.parseColor(if (dark) "#606064" else "#FFFFFF")
    private val controlSurface = Color.parseColor(if (dark) "#444448" else "#ADB4BE")
    private val hintSurface = Color.parseColor(if (dark) "#3A3A3E" else "#C2C8D0")
    private val pressed = Color.parseColor(if (dark) "#77777B" else "#B9BFC8")
    private val selected = Color.parseColor(if (dark) "#414145" else "#BFC5CD")
    private val returnSurface = Color.parseColor("#0066D6")
    private val returnPressed = Color.parseColor("#0051AC")
    private val muted = Color.parseColor(if (dark) "#D1D1D6" else "#4A4F58")
    private val voiceSurface = Color.parseColor(if (dark) "#802631" else "#A32136")
    private val voiceErrorSurface = Color.parseColor(if (dark) "#573D20" else "#785018")
    private val separator = Color.parseColor(if (dark) "#505054" else "#B7BEC7")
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
    // Cached system haptic flags updated via ContentObserver (zero Binder IPC on keypress!).
    private var cachedSystemHapticAllowed: Boolean? = null
    private var observerRegistered = false
    private val hapticObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) {
            cachedSystemHapticAllowed = readSystemHapticAllowed()
        }
    }

    private var state = KeyboardUiState()
    internal var keys = emptyList<Key>()
        private set
    private var expanded = false
    private var shift = Shift.Lower
    private var lastShift = -1L
    private var tab = 0
    private var preeditSegments: List<Pair<String, Boolean>> = emptyList()
    private var preeditRawSuffix = ""
    internal var pendingInitialLabel = ""
        private set
    private var sideOffset = 0f
    private var stripOffset = 0f
    private var gridOffset = 0f
    private var press: Press? = null
    private var popup: PopupMenu? = null
    private var repeatCount = 0
    private val repeat = Runnable { repeatBackspace() }
    private val longPress = Runnable { openCandidateMenu() }
    private val flingStep = Runnable { stepFling() }
    private val voiceHold = Runnable {
        val active = press ?: return@Runnable
        if (active.key.action == KeyboardAction.Voice && !active.dragged) {
            active.heldVoice = true
            if (state.settings.haptics) systemHaptic(HapticFeedbackConstants.LONG_PRESS)
            onAction(KeyboardAction.VoiceHold)
        }
    }

    private data class Press(val id: Int, val key: Key, val x: Float, val y: Float) {
        var lastX = x
        var lastY = y
        var dragged = false
        var consumed = false
        var heldVoice = false
        var leftBounds = false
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
            // Tests or restricted contexts may not support observing System settings.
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
        this.state = state
        if (state.voiceStatus != previous.voiceStatus) {
            contentDescription = state.voiceStatus.takeIf { it.isNotEmpty() }
        }
        // P1-1: Fast path when ONLY voiceLevel changed (10Hz volume ticks) — repaint without rebuilding layout!
        val layoutUnchanged = previous.copy(voiceLevel = state.voiceLevel) == state
        if (layoutUnchanged) {
            invalidate()
            return
        }
        val old = previous.composition
        if (old.candidates != state.composition.candidates) {
            stopFling()
            stripOffset = 0f
            gridOffset = 0f
        }
        if (old != state.composition || previous.schemeHints != state.schemeHints || previous.settings.chineseMode != state.settings.chineseMode) {
            updatePreeditDisplay(state)
        }
        val parityChanged = (old.digits.size % 2) != (state.composition.digits.size % 2)
        if (old.pinyinChoices != state.composition.pinyinChoices || old.active != state.composition.active || parityChanged) {
            sideOffset = 0f
        }
        if (state.composition.candidates.isEmpty()) expanded = false
        rebuild()
    }

    private fun updatePreeditDisplay(state: KeyboardUiState) {
        val composition = state.composition
        if (!composition.active) {
            preeditSegments = emptyList()
            preeditRawSuffix = ""
            pendingInitialLabel = ""
            return
        }
        val mode = state.settings.chineseMode
        if (mode == ChineseInputMode.T9Shuangpin) {
            val pairs = composition.digits.chunked(2)
            val pending = pairs.lastOrNull()?.singleOrNull()
            val completed = if (pending == null) pairs else pairs.dropLast(1)
            val readings = composition.candidates.firstOrNull { it.consumedSyllables == pairs.size }?.pinyin.orEmpty().split(' ')
            preeditSegments = completed.mapIndexed { i, digits ->
                val locked = composition.locks[i]
                val text = locked ?: readings.getOrNull(i)?.takeIf { it.isNotEmpty() } ?: digits.joinToString("")
                text to (locked != null)
            }
            val raw = completed.joinToString(" ") { it.joinToString("") }
            preeditRawSuffix = if (raw.isNotEmpty()) "  |  $raw" else ""
            pendingInitialLabel = pending?.let { layout.initials(it, state).joinToString("/") }.orEmpty()
        } else {
            // T9Quanpin or QwertyQuanpin: display segmented pinyin from top candidate (with locked syllables highlighted).
            val topReading = composition.candidates.firstOrNull()?.pinyin.orEmpty().split(' ').filter { it.isNotEmpty() }
            val lockedValues = composition.locks.values.toList()
            preeditSegments = if (topReading.isNotEmpty()) {
                topReading.mapIndexed { idx, syl ->
                    val isLocked = idx < lockedValues.size && lockedValues[idx] == syl
                    syl to isLocked
                }
            } else {
                listOf(composition.preedit to false)
            }
            preeditRawSuffix = if (mode == ChineseInputMode.T9Quanpin && composition.preedit.isNotEmpty()) {
                "  |  ${composition.preedit}"
            } else ""
            pendingInitialLabel = ""
        }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) = rebuild()

    private fun rebuild() {
        if (width == 0 || height == 0) return
        text.textSize = 18 * dp * theme.fontScale
        text.typeface = Typeface.DEFAULT
        keys = layout.build(panel, width.toFloat(), height.toFloat(), state, expanded, shift, tab, sideOffset, stripOffset, gridOffset) {
            text.measureText(it) + 24 * dp
        }
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        paint.color = separator
        canvas.drawRect(0f, 0f, width.toFloat(), dp, paint)
        if (Panels.isChinese(panel) && state.composition.active && state.voiceStatus.isEmpty()) {
            drawPreeditBar(canvas)
        }
        for (key in keys) drawKey(canvas, key)
        if (state.voiceStatus.isNotEmpty()) drawVoiceStatus(canvas)
        val active = press
        val showPopup = !state.privateInput && (panel == Panels.English || panel == Panels.FullPinyin) &&
            active != null && !active.leftBounds && !active.consumed && isPopupLetter(active.key)
        if (showPopup) {
            val active = checkNotNull(press)
            val center = active.key.bounds.centerX()
            val size = 44 * dp
            val left = (center - size / 2).coerceIn(0f, (width - size).coerceAtLeast(0f))
            // Pops cleanly into the fixed 48dp header band even for the top row (qwertyuiop)!
            val top = (active.key.bounds.top - size + 4 * dp).coerceAtLeast(2 * dp)
            labelBounds.set(left, top, left + size, top + size)
            paint.color = shadow
            canvas.drawRoundRect(left, top + dp, left + size, top + size + dp, theme.keyRadiusDp * dp, theme.keyRadiusDp * dp, paint)
            paint.color = surface
            canvas.drawRoundRect(labelBounds, theme.keyRadiusDp * dp, theme.keyRadiusDp * dp, paint)
            drawLabel(canvas, active.key.label, labelBounds, 26f, foreground)
        }
    }

    private fun drawPreeditBar(canvas: Canvas) {
        val right = width - 10 * dp
        var labelRight = right
        if (pendingInitialLabel.isNotEmpty()) {
            text.textSize = 12.5f * dp * theme.fontScale
            text.typeface = Typeface.DEFAULT_BOLD
            val pendingWidth = (text.measureText(pendingInitialLabel) + 10 * dp).coerceAtMost(width * .45f)
            val pendingLeft = right - pendingWidth
            labelBounds.set(pendingLeft, 2 * dp, right, layout.preeditHeight - 1 * dp)
            paint.color = selected
            canvas.drawRoundRect(labelBounds, 4 * dp, 4 * dp, paint)
            drawLabel(canvas, pendingInitialLabel, labelBounds, 12.5f, foreground, bold = true, shrink = true)
            labelRight = pendingLeft - 6 * dp
        }
        // Render segmented preedit with locked syllables highlighted in accent color!
        var x = 10 * dp
        val baselineY = layout.preeditHeight / 2f - (text.ascent() + text.descent()) / 2f
        text.textSize = 13f * dp * theme.fontScale
        val baseline = layout.preeditHeight / 2f - (text.ascent() + text.descent()) / 2f
        val y = if (baseline.isFinite()) baseline else baselineY
        preeditSegments.forEachIndexed { index, (seg, locked) ->
            if (x >= labelRight) return@forEachIndexed
            if (index > 0) {
                text.color = muted
                text.typeface = Typeface.DEFAULT
                canvas.drawText("'", x, y, text)
                x += text.measureText("'")
            }
            text.color = if (locked) accent else foreground
            text.typeface = if (locked) Typeface.DEFAULT_BOLD else Typeface.DEFAULT_BOLD
            val w = text.measureText(seg)
            if (locked) {
                paint.color = accent
                canvas.drawRect(x, layout.preeditHeight - 1.5f * dp, (x + w).coerceAtMost(labelRight), layout.preeditHeight, paint)
            }
            canvas.drawText(seg, x, y, text)
            x += w
        }
        if (preeditRawSuffix.isNotEmpty() && x < labelRight) {
            text.color = muted
            text.typeface = Typeface.DEFAULT
            val remain = (labelRight - x).coerceAtLeast(0f)
            val shown = TextUtils.ellipsize(preeditRawSuffix, text, remain, TextUtils.TruncateAt.END).toString()
            canvas.drawText(shown, x, y, text)
        }
    }

    private fun drawKey(canvas: Canvas, key: Key) {
        val bounds = keyBounds.apply { set(key.bounds) }
        val down = press?.let { !it.leftBounds && it.key.bounds == key.bounds && it.key.action == key.action && it.key.control == key.control } == true
        val functionKey = key.gesture == Gesture.SideScroll || key.action == KeyboardAction.Backspace ||
            key.action == KeyboardAction.Voice || key.action == KeyboardAction.Return || key.action is KeyboardAction.Switch ||
            key.action == KeyboardAction.Pinyin('\'') || key.control == "shift" || key.control.startsWith("tab")
        val primaryReturn = key.action == KeyboardAction.Enter && key.label != "↵"
        canvas.save()
        key.clip?.let { canvas.clipRect(it) }
        if (!key.plain) {
            bounds.inset(2 * dp, 2 * dp)
            val radius = theme.keyRadiusDp * dp
            paint.color = shadow
            canvas.drawRoundRect(bounds.left, bounds.top + theme.keyElevationDp * dp, bounds.right, bounds.bottom + theme.keyElevationDp * dp, radius, radius, paint)
            paint.color = when {
                key.action == KeyboardAction.Voice && state.voiceRecording -> voiceSurface
                primaryReturn -> if (down) returnPressed else returnSurface
                down -> pressed
                key.mutedText -> hintSurface
                key.accent && functionKey -> surface
                functionKey || key.action == KeyboardAction.Enter -> controlSurface
                else -> surface
            }
            canvas.drawRoundRect(bounds, radius, radius, paint)
        } else if (down || key.accent) {
            bounds.inset(2 * dp, 3 * dp)
            paint.color = if (down) pressed else selected
            canvas.drawRoundRect(bounds, 5 * dp, 5 * dp, paint)
        }
        val color = when {
            primaryReturn -> Color.WHITE
            key.mutedText -> muted
            key.plain && key.accent && key.action == KeyboardAction.TogglePinyin -> accent
            else -> foreground
        }
        if (key.hint.isEmpty()) {
            if (key.action == KeyboardAction.Voice) {
                if (state.voiceRecording && !key.plain) {
                    paint.color = Color.WHITE
                    val half = 6 * dp
                    canvas.drawRoundRect(
                        bounds.centerX() - half,
                        bounds.centerY() - half,
                        bounds.centerX() + half,
                        bounds.centerY() + half,
                        2 * dp,
                        2 * dp,
                        paint,
                    )
                } else drawMicrophone(canvas, bounds, if (key.plain) 0.8f else 1f)
            } else {
                val size = when {
                    key.gesture == Gesture.SideScroll -> if (key.mutedText) 14f else 15.5f
                    key.plain && key.action == KeyboardAction.TogglePinyin -> 13.5f
                    key.plain && (key.action == KeyboardAction.OpenSettings || key.action == KeyboardAction.DismissKeyboard) -> 17f
                    key.plain -> 17.5f
                    key.action == KeyboardAction.Enter || key.action is KeyboardAction.Switch || key.action == KeyboardAction.Return || key.action == KeyboardAction.Pinyin('\'') -> 14f
                    key.control.startsWith("tab") -> 14f
                    (panel == Panels.English || panel == Panels.FullPinyin) && isPopupLetter(key) -> 22f
                    else -> 18f
                }
                drawLabel(
                    canvas,
                    key.label,
                    bounds,
                    size,
                    color,
                    bold = (key.plain && key.accent) || (key.gesture == Gesture.SideScroll && !key.mutedText),
                    shrink = key.action == KeyboardAction.Enter || key.control.startsWith("tab") ||
                        key.gesture == Gesture.SideScroll || key.action is KeyboardAction.Switch ||
                        key.action == KeyboardAction.TogglePinyin || key.action == KeyboardAction.Pinyin('\''),
                )
            }
        } else {
            val split = bounds.centerY() + 4 * dp
            val headingTop = if (key.cornerHint.isEmpty()) bounds.top else bounds.top + 8 * dp
            labelBounds.set(bounds.left, headingTop, bounds.right, split)
            drawLabel(canvas, key.label, labelBounds, 18f, color, shrink = true)
            labelBounds.set(bounds.left, split, bounds.right, bounds.bottom)
            drawLabel(canvas, key.hint, labelBounds, 10f, muted, shrink = true)
        }
        if (key.cornerHint.isNotEmpty()) {
            text.color = muted
            text.textSize = 10 * dp * theme.fontScale
            text.typeface = Typeface.DEFAULT
            val right = bounds.right - 5 * dp
            val top = bounds.top + 2 * dp
            canvas.drawText(key.cornerHint, right - text.measureText(key.cornerHint), top - text.ascent(), text)
        }
        canvas.restore()
    }

    private fun drawVoiceStatus(canvas: Canvas) {
        val top = 5 * dp
        val bottom = layout.headerHeight - 5 * dp
        val center = (top + bottom) / 2
        val cancelReserved = 46 * dp
        paint.color = when {
            state.voiceRecording -> voiceSurface
            state.voiceError -> voiceErrorSurface
            else -> returnSurface
        }
        canvas.drawRoundRect(8 * dp, top, width - 8 * dp, bottom, 9 * dp, 9 * dp, paint)
        paint.color = Color.WHITE
        canvas.drawCircle(20 * dp, center, 4 * dp, paint)
        val meterWidth = if (state.voiceRecording) 32 * dp else 0f
        labelBounds.set(30 * dp, top, width - cancelReserved - meterWidth - 8 * dp, bottom)
        drawLabel(canvas, state.voiceStatus, labelBounds, 15.5f, Color.WHITE, centered = false, bold = true, shrink = true)
        if (state.voiceRecording) {
            val bars = (state.voiceLevel / 2048).coerceIn(0, 5)
            for (index in 0 until 5) {
                val x = width - cancelReserved - (6 + (4 - index) * 5) * dp
                val half = if (index < bars) (4 + index) * dp else dp
                canvas.drawRoundRect(x, center - half, x + 3 * dp, center + half, dp, dp, paint)
            }
        }
        // Draw explicit cancel '✕' on the right edge of the voice banner.
        labelBounds.set(width - cancelReserved - 4 * dp, top, width - 8 * dp, bottom)
        drawLabel(canvas, "✕", labelBounds, 16f, Color.WHITE, bold = true)
    }

    private fun drawMicrophone(canvas: Canvas, bounds: RectF, scale: Float = 1f) {
        val x = bounds.centerX()
        val y = bounds.centerY()
        iconPaint.color = foreground
        iconBounds.set(x - 3.2f * dp * scale, y - 9 * dp * scale, x + 3.2f * dp * scale, y + dp * scale)
        canvas.drawRoundRect(iconBounds, 3.2f * dp * scale, 3.2f * dp * scale, iconPaint)
        iconBounds.set(x - 6 * dp * scale, y - 5 * dp * scale, x + 6 * dp * scale, y + 7 * dp * scale)
        canvas.drawArc(iconBounds, 0f, 180f, false, iconPaint)
        canvas.drawLine(x, y + 7 * dp * scale, x, y + 10 * dp * scale, iconPaint)
        canvas.drawLine(x - 3 * dp * scale, y + 10 * dp * scale, x + 3 * dp * scale, y + 10 * dp * scale, iconPaint)
    }

    private fun drawLabel(
        canvas: Canvas,
        label: String,
        bounds: RectF,
        size: Float,
        color: Int,
        centered: Boolean = true,
        bold: Boolean = false,
        shrink: Boolean = false,
    ) {
        val width = (bounds.width() - 6 * dp).coerceAtLeast(0f)
        text.color = color
        text.textSize = size * dp * theme.fontScale
        text.typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        val measured = text.measureText(label)
        if (shrink && measured > width && measured > 0f) text.textSize *= width / measured
        val displayed = if (measured <= width || shrink) label else TextUtils.ellipsize(label, text, width, TextUtils.TruncateAt.END).toString()
        val finalWidth = if (displayed == label && !shrink) measured else text.measureText(displayed)
        val x = if (centered) bounds.centerX() - finalWidth / 2 else bounds.left
        canvas.drawText(displayed, x, bounds.centerY() - (text.ascent() + text.descent()) / 2, text)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val index = event.actionIndex
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val x = event.getX(index)
                val y = event.getY(index)
                val key = keys.firstOrNull { it.bounds.contains(x, y) && it.clip?.contains(x, y) != false }
                // P1-1: Never cancel an active PTT Voice hold if a second finger accidentally brushes dead space.
                if (press?.key?.action == KeyboardAction.Voice) {
                    if (key == null || (key.action == null && key.control.isEmpty())) return true
                    cancelPress()
                } else {
                    finishPress()
                }
                stopFling()
                if (key != null && (key.action != null || key.control.isNotEmpty() || key.gesture == Gesture.SideScroll)) {
                    press = Press(event.getPointerId(index), key, x, y)
                    repeatCount = 0
                    if (isScrollGesture(key.gesture)) {
                        velocityTracker?.recycle()
                        velocityTracker = VelocityTracker.obtain().also { it.addMovement(event) }
                    }
                    if (key.action != null || key.control.isNotEmpty()) haptic()
                    if (key.action == KeyboardAction.Voice) {
                        onAction(KeyboardAction.VoiceDown)
                        postDelayed(voiceHold, 220)
                    }
                    if (key.gesture == Gesture.Backspace) postDelayed(repeat, 320)
                    if (key.action is KeyboardAction.Select) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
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
                recycleTracker()
                cancelPress()
            }
        }
        return true
    }

    private fun isScrollGesture(gesture: Gesture) =
        gesture == Gesture.SideScroll || gesture == Gesture.StripScroll || gesture == Gesture.GridScroll

    private fun move(active: Press, x: Float, y: Float) {
        val dx = x - active.x
        val dy = y - active.y
        if (active.key.action == KeyboardAction.Voice) {
            if (!active.consumed && dx < -24 * dp && abs(dx) > abs(dy)) {
                active.consumed = true
                removeCallbacks(voiceHold)
                onAction(KeyboardAction.VoiceCancel)
            }
            return
        }
        // P1-1: Never drop Gesture.Tap keystrokes on minor thumb jitter (> scaledTouchSlop).
        // Keep the tap active while inside the key + forgiving margin; never call rebuild() on Tap moves!
        if (active.key.gesture == Gesture.Tap) {
            val margin = maxOf(14 * dp, active.key.bounds.height() * 0.45f)
            val inside = x >= active.key.bounds.left - margin &&
                x <= active.key.bounds.right + margin &&
                y >= active.key.bounds.top - margin &&
                y <= active.key.bounds.bottom + margin
            if (active.leftBounds != !inside) {
                active.leftBounds = !inside
                invalidate()
            }
            return
        }
        if (abs(dx) <= slop && abs(dy) <= slop && !active.dragged) return
        active.dragged = true
        removeCallbacks(repeat)
        removeCallbacks(longPress)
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
        if (active.key.action == KeyboardAction.Voice) {
            if (!active.consumed) onAction(if (active.heldVoice) KeyboardAction.VoiceRelease else KeyboardAction.Voice)
            return
        }
        if (active.dragged || active.consumed || active.leftBounds) return
        val key = active.key
        if (key.action == null && key.control.isEmpty()) return
        performClick()
        when {
            key.control == "expand" -> {
                expanded = !expanded
                gridOffset = 0f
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
                tab = key.control.last().digitToInt()
                rebuild()
            }
            key.action != null -> {
                onAction(key.action)
                if (shift == Shift.Once && isEnglishLetter(key)) {
                    shift = Shift.Lower
                    lastShift = -1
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
        // P1-1: 2-stage acceleration (55ms -> 28ms after 8 repeats).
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
        val allowed = if (observerRegistered) {
            cachedSystemHapticAllowed ?: readSystemHapticAllowed().also { cachedSystemHapticAllowed = it }
        } else {
            readSystemHapticAllowed()
        }
        return allowed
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
        val active = press
        press = null
        removeCallbacks(voiceHold)
        if (cancelVoice && active?.key?.action == KeyboardAction.Voice && !active.consumed) {
            onAction(KeyboardAction.VoiceCancel)
        }
        removeCallbacks(repeat)
        removeCallbacks(longPress)
        invalidate()
    }

    override fun onDetachedFromWindow() {
        unregisterHapticObserver()
        stopFling()
        recycleTracker()
        cancelPress()
        popup?.dismiss()
        super.onDetachedFromWindow()
    }
}
