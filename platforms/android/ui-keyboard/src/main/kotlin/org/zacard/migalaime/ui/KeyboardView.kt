package org.zacard.migalaime.ui

import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.media.AudioAttributes
import android.os.Build
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.text.TextPaint
import android.text.TextUtils
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.widget.PopupMenu
import org.zacard.migalaime.spi.ImeThemeTokens
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardPanelProvider
import org.zacard.migalaime.spi.KeyboardPanelView
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import kotlin.math.abs

// AOSP 15 declares this System setting @Readable. The field itself is outside the public SDK.
internal const val KEYBOARD_VIBRATION_SETTING = "keyboard_vibration_enabled"

fun keyboardTheme(context: Context): ImeThemeTokens {
    val dark = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    return if (dark) ImeThemeTokens("#222528", "#F3F5F4", "#86D8C5", 6f, 1f, 1f, "#101213")
    else ImeThemeTokens("#E6ECEB", "#182323", "#006655", 6f, 1f, 1f, "#CFD8D6")
}

fun defaultKeyboardPanels(): List<KeyboardPanelProvider> =
    listOf(Panels.Chinese, Panels.English, Panels.Number, Panels.Symbols).map { StandardPanel(it) }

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
    private val text = TextPaint(Paint.ANTI_ALIAS_FLAG)
    private val labelBounds = RectF()
    private val keyBounds = RectF()
    private val foreground = Color.parseColor(theme.foreground)
    private val accent = Color.parseColor(theme.accent)
    private val dark = Color.red(foreground) > 128
    private val surface = Color.parseColor(if (dark) "#373C40" else "#FFFFFF")
    private val pressed = Color.parseColor(if (dark) "#465B57" else "#BAE0D7")
    private val accentSurface = Color.parseColor(if (dark) "#324B46" else "#CDEAE4")
    private val muted = Color.parseColor(if (dark) "#BBC6C2" else "#48605A")
    private val shadow = Color.parseColor(theme.keyShadowColor)
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private val touchVibrator by lazy { context.getSystemService(Vibrator::class.java) }
    private val vibrationAttributes by lazy {
        AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
    }
    private var state = KeyboardUiState()
    internal var keys = emptyList<Key>()
        private set
    private var expanded = false
    private var shift = Shift.Lower
    private var lastShift = -1L
    private var tab = 0
    private var preeditLabel = "米旮旯3"
    private var sideOffset = 0f
    private var stripOffset = 0f
    private var gridOffset = 0f
    private var press: Press? = null
    private var popup: PopupMenu? = null
    private val repeat = Runnable { repeatBackspace() }
    private val longPress = Runnable { openCandidateMenu() }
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
    }

    init {
        isClickable = true
        setBackgroundColor(Color.parseColor(theme.background))
    }

    override fun render(state: KeyboardUiState) {
        val old = this.state.composition
        if (state.composition == old && state == this.state) return
        this.state = state
        if (old.candidates != state.composition.candidates) {
            stripOffset = 0f
            gridOffset = 0f
        }
        if (old != state.composition) {
            val composition = state.composition
            val span = (composition.digits.size + 1) / 2
            val readings = composition.candidates.firstOrNull { it.consumedSyllables == span }?.pinyin.orEmpty().split(' ')
            val segments = composition.digits.chunked(2).mapIndexed { i, digits ->
                composition.locks[i] ?: readings.getOrNull(i)?.takeIf { it.isNotEmpty() } ?: digits.joinToString("")
            }.joinToString("'")
            val raw = composition.digits.chunked(2).joinToString(" ") { it.joinToString("") }
            preeditLabel = if (composition.active) "$segments  |  $raw" else "米旮旯3"
        }
        if (old.pinyinChoices != state.composition.pinyinChoices || old.active != state.composition.active) sideOffset = 0f
        if (state.composition.candidates.isEmpty()) expanded = false
        rebuild()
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
        if (panel == Panels.Chinese) {
            labelBounds.set(10 * dp, 0f, width - 10 * dp, layout.preeditHeight)
            drawLabel(canvas, state.voiceStatus.ifEmpty { preeditLabel }, labelBounds, 13f, muted, false)
            if (state.voiceStatus.isNotEmpty()) {
                paint.color = accent
                val bars = (state.voiceLevel / 2048).coerceIn(0, 10)
                for (i in 0 until bars) {
                    val x = width - (12 + 5 * i) * dp
                    val half = (3 + i % 3 * 2) * dp
                    canvas.drawRect(x, 14 * dp - half, x + 2 * dp, 14 * dp + half, paint)
                }
            }
        }
        for (key in keys) drawKey(canvas, key)
        val active = press
        if (!state.privateInput && panel == Panels.English && active != null && !active.dragged && !active.consumed && isLetter(active.key)) {
            val center = active.key.bounds.centerX()
            val size = 40 * dp
            val left = (center - size / 2).coerceIn(0f, (width - size).coerceAtLeast(0f))
            val top = (active.key.bounds.top - size + 4 * dp).coerceAtLeast(0f)
            labelBounds.set(left, top, left + size, top + size)
            paint.color = accentSurface
            canvas.drawRoundRect(labelBounds, theme.keyRadiusDp * dp, theme.keyRadiusDp * dp, paint)
            drawLabel(canvas, active.key.label, labelBounds, 24f, accent)
        }
    }

    private fun drawKey(canvas: Canvas, key: Key) {
        val bounds = keyBounds.apply { set(key.bounds) }
        val down = press?.key?.let { it.bounds == key.bounds && it.action == key.action && it.control == key.control } == true
        canvas.save()
        key.clip?.let { canvas.clipRect(it) }
        if (!key.plain) {
            bounds.inset(2 * dp, 2 * dp)
            val radius = theme.keyRadiusDp * dp
            paint.color = shadow
            canvas.drawRoundRect(bounds.left, bounds.top + theme.keyElevationDp * dp, bounds.right, bounds.bottom + theme.keyElevationDp * dp, radius, radius, paint)
            paint.color = if (down) pressed else if (key.accent) accentSurface else surface
            canvas.drawRoundRect(bounds, radius, radius, paint)
        } else if (down) {
            paint.color = pressed
            canvas.drawRect(bounds, paint)
        }
        val color = if (key.accent) accent else foreground
        if (key.hint.isEmpty()) {
            drawLabel(canvas, key.label, bounds, if (key.gesture == Gesture.SideScroll) 16f else 18f, color,
                bold = key.accent, shrink = key.action == KeyboardAction.Enter || key.control.startsWith("tab"))
        } else {
            val split = bounds.centerY() + 1 * dp
            labelBounds.set(bounds.left, bounds.top, bounds.right, split)
            drawLabel(canvas, key.label, labelBounds, 17f, color, bold = true)
            labelBounds.set(bounds.left, split, bounds.right, bounds.bottom)
            drawLabel(canvas, key.hint, labelBounds, 10f, muted, shrink = true)
        }
        canvas.restore()
    }

    private fun drawLabel(canvas: Canvas, label: String, bounds: RectF, size: Float, color: Int,
                          centered: Boolean = true, bold: Boolean = false, shrink: Boolean = false) {
        val width = (bounds.width() - 6 * dp).coerceAtLeast(0f)
        text.color = color
        text.textSize = size * dp * theme.fontScale
        text.typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        val measured = text.measureText(label)
        if (shrink && measured > width && measured > 0f) text.textSize *= width / measured
        val displayed = if (measured <= width || shrink) label else TextUtils.ellipsize(label, text, width, TextUtils.TruncateAt.END).toString()
        val x = if (centered) bounds.centerX() - text.measureText(displayed) / 2 else bounds.left
        canvas.drawText(displayed, x, bounds.centerY() - (text.ascent() + text.descent()) / 2, text)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val index = event.actionIndex
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                if (press?.key?.action == KeyboardAction.Voice) cancelPress() else finishPress()
                val x = event.getX(index)
                val y = event.getY(index)
                val key = keys.firstOrNull { it.bounds.contains(x, y) && it.clip?.contains(x, y) != false }
                if (key != null) {
                    press = Press(event.getPointerId(index), key, x, y)
                    haptic()
                    if (key.action == KeyboardAction.Voice) {
                        onAction(KeyboardAction.VoiceDown)
                        postDelayed(voiceHold, 220)
                    }
                    if (key.gesture == Gesture.Backspace) postDelayed(repeat, 360)
                    if (key.action is KeyboardAction.Select) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
                }
                invalidate()
            }
            MotionEvent.ACTION_MOVE -> {
                val active = press ?: return true
                val pointer = event.findPointerIndex(active.id)
                if (pointer >= 0) move(active, event.getX(pointer), event.getY(pointer))
            }
            MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_UP -> {
                val active = press
                if (active != null && active.id == event.getPointerId(index)) {
                    move(active, event.getX(index), event.getY(index))
                    finishPress()
                }
            }
            MotionEvent.ACTION_CANCEL -> cancelPress()
        }
        return true
    }

    private fun move(active: Press, x: Float, y: Float) {
        val dx = x - active.x
        val dy = y - active.y
        if (abs(dx) <= slop && abs(dy) <= slop && !active.dragged) return
        if (active.key.action == KeyboardAction.Voice) {
            if (!active.consumed && dx < -24 * dp && abs(dx) > abs(dy)) {
                active.consumed = true
                removeCallbacks(voiceHold)
                onAction(KeyboardAction.VoiceCancel)
            }
            return
        }
        active.dragged = true
        removeCallbacks(repeat)
        removeCallbacks(longPress)
        when (active.key.gesture) {
            Gesture.Cursor -> {
                val steps = ((x - active.lastX) / (13 * dp)).toInt()
                if (steps != 0) {
                    active.lastX += steps * 13 * dp
                    onAction(KeyboardAction.Cursor(steps))
                }
            }
            Gesture.Backspace -> if (!active.consumed && dx < -24 * dp && abs(dx) > abs(dy)) {
                active.consumed = true
                onAction(KeyboardAction.Clear)
            }
            Gesture.SideScroll -> sideOffset = (sideOffset - y + active.lastY).coerceIn(0f, layout.sideLimit)
            Gesture.StripScroll -> stripOffset = (stripOffset - x + active.lastX).coerceIn(0f, layout.stripLimit)
            Gesture.GridScroll -> gridOffset = (gridOffset - y + active.lastY).coerceIn(0f, layout.gridLimit)
            Gesture.Tap -> Unit
        }
        if (active.key.gesture != Gesture.Cursor) active.lastX = x
        active.lastY = y
        rebuild()
    }

    private fun finishPress() {
        val active = press ?: return
        cancelPress(cancelVoice = false)
        if (active.key.action == KeyboardAction.Voice) {
            if (!active.consumed) onAction(if (active.heldVoice) KeyboardAction.VoiceRelease else KeyboardAction.Voice)
            return
        }
        if (active.dragged || active.consumed) return
        performClick()
        val key = active.key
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
                if (shift == Shift.Once && isLetter(key)) {
                    shift = Shift.Lower
                    lastShift = -1
                    rebuild()
                }
            }
        }
    }

    private fun isLetter(key: Key) = (key.action as? KeyboardAction.Text)?.value?.singleOrNull()?.isLetter() == true

    private fun repeatBackspace() {
        val active = press ?: return
        if (active.dragged) return
        active.consumed = true
        onAction(KeyboardAction.Backspace)
        postDelayed(repeat, 55)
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

    @Suppress("DEPRECATION")
    private fun customTapAllowed(): Boolean = try {
        val resolver = context.contentResolver
        isHapticFeedbackEnabled &&
            Settings.System.getInt(resolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 1) != 0 &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM ||
                Settings.System.getInt(resolver, KEYBOARD_VIBRATION_SETTING, 1) != 0)
    } catch (_: RuntimeException) {
        // A failed read cannot establish whether the user opted out of custom tap feedback.
        false
    }

    @Suppress("DEPRECATION") // AudioAttributes overload supports the API 26 minimum.
    @android.annotation.SuppressLint("MissingPermission") // Requested by the host; a missing grant falls back to the View.
    private fun vibrateTap(duration: Int): Boolean {
        return try {
            val vibrator = touchVibrator ?: return false
            if (!vibrator.hasVibrator()) return false
            vibrator.vibrate(VibrationEffect.createOneShot(duration.coerceIn(1, 50).toLong(),
                VibrationEffect.DEFAULT_AMPLITUDE), vibrationAttributes)
            true
        } catch (_: RuntimeException) {
            false
        }
    }

    private fun systemHaptic(feedback: Int) {
        try {
            performHapticFeedback(feedback)
        } catch (_: RuntimeException) {
            // Hardware feedback is optional; do not interrupt input dispatch.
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
        cancelPress()
        popup?.dismiss()
        super.onDetachedFromWindow()
    }
}
