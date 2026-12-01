package org.zacard.migalaime.ui

import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.ContextWrapper
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.RectF
import android.os.Looper
import android.os.SystemClock
import android.os.Vibrator
import android.provider.Settings
import android.view.MotionEvent
import android.view.HapticFeedbackConstants
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.ClassName
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowSystemVibrator
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.PinyinChoice
import java.time.Duration

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class KeyboardViewTest {
    private val context = RuntimeEnvironment.getApplication()
    private val actions = mutableListOf<KeyboardAction>()

    @Test fun rolloverCommitsFirstOnSecondDownAndRetainsSecondAfterFirstUp() {
        val view = keyboard()
        val first = view.bounds("2 abc")
        val second = view.bounds("8 tuv")
        val a = Finger(4, first.centerX(), first.centerY())
        val b = Finger(7, second.centerX(), second.centerY())
        view.touch(MotionEvent.ACTION_DOWN, a)
        view.touch(MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), a, b)
        assertEquals(listOf(KeyboardAction.Digit(2)), actions)
        view.touch(MotionEvent.ACTION_POINTER_UP, a, b)
        view.touch(MotionEvent.ACTION_UP, b)
        assertEquals(listOf(KeyboardAction.Digit(2), KeyboardAction.Digit(8)), actions)
    }

    @Test fun rolloverAlsoHandlesSecondFingerLiftingFirst() {
        val view = keyboard()
        val a = view.bounds("6 mno").finger(0)
        val b = view.bounds("3 def").finger(1)
        view.touch(MotionEvent.ACTION_DOWN, a)
        view.touch(MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), a, b)
        view.touch(MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), a, b)
        view.touch(MotionEvent.ACTION_UP, a)
        assertEquals(listOf(KeyboardAction.Digit(6), KeyboardAction.Digit(3)), actions)
    }

    @Test fun cursorSlideProducesStepsInBothDirectionsAndSuppressesSpace() {
        for ((panel, label) in listOf(Panels.Chinese to "0 / ␣", Panels.English to "␣")) {
            actions.clear()
            val view = keyboard(panel)
            val start = view.bounds(label).finger(0)
            val density = view.resources.displayMetrics.density
            view.touch(MotionEvent.ACTION_DOWN, start)
            view.touch(MotionEvent.ACTION_MOVE, start.copy(x = start.x + 41 * density))
            view.touch(MotionEvent.ACTION_MOVE, start.copy(x = start.x + 19 * density))
            view.touch(MotionEvent.ACTION_UP, start.copy(x = start.x + 19 * density))
            assertEquals(listOf(KeyboardAction.Cursor(3), KeyboardAction.Cursor(-1)), actions)
        }
    }

    @Test fun backspaceSwipeClearsOnceAndTapDeletesOnce() {
        val view = keyboard()
        val start = view.bounds("⌫").finger(0)
        val density = view.resources.displayMetrics.density
        view.touch(MotionEvent.ACTION_DOWN, start)
        view.touch(MotionEvent.ACTION_MOVE, start.copy(x = start.x - 32 * density))
        view.touch(MotionEvent.ACTION_MOVE, start.copy(x = start.x - 60 * density))
        view.touch(MotionEvent.ACTION_UP, start.copy(x = start.x - 60 * density))
        view.tap("⌫")
        assertEquals(listOf(KeyboardAction.Clear, KeyboardAction.Backspace), actions)
    }

    @Test fun backspaceRepeatsUntilRelease() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val view = KeyboardView(activity, Panels.English, keyboardTheme(activity), actions::add)
        activity.setContentView(view)
        view.layout(0, 0, 400, 300)
        val finger = view.bounds("⌫").finger(0)
        view.touch(MotionEvent.ACTION_DOWN, finger)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(475))
        assertEquals(List(3) { KeyboardAction.Backspace }, actions)
        view.touch(MotionEvent.ACTION_UP, finger)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        assertEquals(3, actions.size)
    }

    @Test fun customTapDurationHonorsApplicationAndSystemHapticSwitches() {
        val vibrator = shadowOf(context.getSystemService(Vibrator::class.java))
        vibrator.setHasVibrator(true)
        val view = keyboard()
        fun tapWithDuration(duration: Int, enabled: Boolean = true) {
            view.render(KeyboardUiState(settings = KeyboardSettings(haptics = enabled, hapticDurationMillis = duration)))
            view.tap("2 abc")
        }
        Settings.System.putInt(context.contentResolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 1)
        tapWithDuration(17)
        assertEquals(17L, vibrator.milliseconds)
        tapWithDuration(18, enabled = false)
        assertEquals(17L, vibrator.milliseconds)
        Settings.System.putInt(context.contentResolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 0)
        tapWithDuration(19)
        assertEquals(17L, vibrator.milliseconds)
    }

    @Test
    @Config(sdk = [30, 34, 35])
    fun keyboardVibrationOptOutOnlyAppliesToCustomTapsOnAndroid15AndLater() {
        val resolver = context.contentResolver
        Settings.System.putInt(resolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 1)
        Settings.System.putInt(resolver, KEYBOARD_VIBRATION_SETTING, 0)
        val vibrator = shadowOf(context.getSystemService(Vibrator::class.java))
        vibrator.setHasVibrator(true)
        val view = keyboard()
        val before = shadowOf(view).lastHapticFeedbackPerformed()
        view.render(KeyboardUiState(settings = KeyboardSettings(hapticDurationMillis = 17)))
        view.tap("2 abc")
        assertEquals(if (android.os.Build.VERSION.SDK_INT >= 35) 0L else 17L, vibrator.milliseconds)
        assertEquals(before, shadowOf(view).lastHapticFeedbackPerformed())

        Settings.System.putInt(resolver, KEYBOARD_VIBRATION_SETTING, 1)
        view.tap("2 abc")
        assertEquals(17L, vibrator.milliseconds)
        Settings.System.putString(resolver, KEYBOARD_VIBRATION_SETTING, null)
        view.render(KeyboardUiState(settings = KeyboardSettings(hapticDurationMillis = 18)))
        view.tap("2 abc")
        assertEquals(18L, vibrator.milliseconds)

        Settings.System.putInt(resolver, KEYBOARD_VIBRATION_SETTING, 0)
        for ((index, effect) in listOf(HapticFeedbackConstants.CLOCK_TICK, HapticFeedbackConstants.KEYBOARD_TAP,
            HapticFeedbackConstants.LONG_PRESS).withIndex()) {
            view.render(KeyboardUiState(settings = KeyboardSettings(hapticStrength = index + 1)))
            view.tap("2 abc")
            assertEquals(effect, shadowOf(view).lastHapticFeedbackPerformed())
        }
        assertEquals(List(6) { KeyboardAction.Digit(2) }, actions)
    }

    @Test
    @Config(sdk = [35], shadows = [FailingVibrator::class])
    fun recoverableHapticFailuresDoNotInterruptKeyDispatch() {
        val resolver = context.contentResolver
        Settings.System.putInt(resolver, Settings.System.HAPTIC_FEEDBACK_ENABLED, 1)
        Settings.System.putInt(resolver, KEYBOARD_VIBRATION_SETTING, 1)
        var failRead = false
        var failLookup = false
        val wrapped = object : ContextWrapper(context) {
            override fun getContentResolver(): ContentResolver {
                if (failRead) throw SecurityException("test settings read")
                return super.getContentResolver()
            }

            override fun getSystemService(name: String): Any? {
                if (failLookup && name == Context.VIBRATOR_SERVICE) throw IllegalStateException("test service lookup")
                return super.getSystemService(name)
            }
        }
        val view = KeyboardView(wrapped, Panels.Chinese, keyboardTheme(context), actions::add)
        view.layout(0, 0, 400, 320)
        view.render(KeyboardUiState(settings = KeyboardSettings(hapticDurationMillis = 17)))
        val before = shadowOf(view).lastHapticFeedbackPerformed()
        failRead = true
        view.tap("2 abc")
        assertEquals(before, shadowOf(view).lastHapticFeedbackPerformed())
        failRead = false
        failLookup = true
        view.tap("2 abc")
        assertEquals(HapticFeedbackConstants.KEYBOARD_TAP, shadowOf(view).lastHapticFeedbackPerformed())
        failLookup = false
        val failingVibrator = org.robolectric.shadow.api.Shadow.extract<FailingVibrator>(context.getSystemService(Vibrator::class.java))
        view.render(KeyboardUiState(settings = KeyboardSettings(hapticDurationMillis = 17, hapticStrength = 3)))
        view.tap("2 abc")
        assertEquals(HapticFeedbackConstants.LONG_PRESS, shadowOf(view).lastHapticFeedbackPerformed())
        failingVibrator.failCapability = false
        view.render(KeyboardUiState(settings = KeyboardSettings(hapticDurationMillis = 17, hapticStrength = 1)))
        view.tap("2 abc")
        assertEquals(HapticFeedbackConstants.CLOCK_TICK, shadowOf(view).lastHapticFeedbackPerformed())
        assertEquals(List(4) { KeyboardAction.Digit(2) }, actions)
    }

    @Implements(className = "android.os.SystemVibrator", isInAndroidSdk = false)
    class FailingVibrator : ShadowSystemVibrator() {
        var failCapability = true

        @Implementation
        override fun hasVibrator(): Boolean {
            if (failCapability) throw IllegalStateException("test vibrator capability lookup")
            return true
        }

        @Implementation(minSdk = 31)
        override fun vibrate(uid: Int, opPkg: String, @ClassName("android.os.VibrationEffect") effect: Any,
                             reason: String?, @ClassName("android.os.VibrationAttributes") attributes: Any) {
            throw IllegalStateException("test vibration request")
        }
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun hintToggleChangesBothLabelsAndPaintedOutput() {
        val view = keyboard()
        val withHints = render(view)
        assertEquals("零 a iang ai", view.keys.single { it.label == "2 abc" }.hint)
        view.render(KeyboardUiState(settings = KeyboardSettings(showKeyHints = false)))
        val withoutHints = render(view)
        assertEquals("", view.keys.single { it.label == "2" }.hint)
        assertFalse(withHints.sameAs(withoutHints))
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun privateEnglishKeyKeepsHighlightWithoutDrawingCharacterPreview() {
        val view = keyboard(Panels.English)
        val settings = KeyboardSettings(haptics = false)
        view.render(KeyboardUiState(settings = settings, allowChinese = false, privateInput = true))
        val key = view.bounds("a")
        val idle = render(view)
        view.touch(MotionEvent.ACTION_DOWN, key.finger(0))
        val privatePress = render(view)
        assertFalse(idle.sameAs(privatePress))
        val x = key.centerX().toInt()
        val y = (key.top - 10 * view.resources.displayMetrics.density).toInt()
        assertEquals(idle.getPixel(x, y), privatePress.getPixel(x, y))
        view.render(KeyboardUiState(settings = settings, allowChinese = false))
        assertTrue(privatePress.getPixel(x, y) != render(view).getPixel(x, y))
    }

    @Test fun candidatesRetainIndexAndPinyinChoiceAndExpandToGrid() {
        val view = keyboard()
        val candidates = (0 until 50).map {
            Candidate("候选$it", "zhou mo", if (it == 0) CandidateKind.WholeSentence else CandidateKind.Prefix, 1)
        }
        val pinyin = PinyinChoice(0, "zhou")
        view.render(KeyboardUiState(Composition("8166", listOf(8, 1, 6, 6), candidates = candidates, pinyinChoices = listOf(pinyin))))
        view.tap("zhou")
        view.tap("∨")
        assertTrue(view.keys.any { it.label == "候选8" && it.gesture == Gesture.GridScroll })
        val gridCandidate = view.keys.single { it.label == "候选8" && it.gesture == Gesture.GridScroll }
        view.tap(gridCandidate.bounds)
        assertEquals(listOf(KeyboardAction.Lock(pinyin), KeyboardAction.Select(8, candidates[8])), actions)
    }

    @Test fun englishShiftIsOneShotAndDoubleTapLocksCaps() {
        val view = keyboard(Panels.English)
        view.tap("⇧")
        view.tap("Q")
        view.tap("q")
        view.tap("⇧")
        view.tap("⇧")
        view.tap("Q")
        view.tap("Q")
        view.tap("⇪")
        view.tap("q")
        assertEquals(listOf("Q", "q", "Q", "Q", "q").map { KeyboardAction.Text(it) }, actions)
    }

    @Test fun panelSwitchKeysAndPairedSymbolsPublishTypedActions() {
        val chinese = keyboard()
        chinese.tap("中 / 英")
        chinese.tap("123")
        chinese.tap("符")
        keyboard(Panels.Number).tap("返回")
        val symbols = keyboard(Panels.Symbols)
        symbols.tap("成对括号")
        symbols.tap("（）")
        assertEquals(listOf(
            KeyboardAction.Switch(Panels.English), KeyboardAction.Switch(Panels.Number),
            KeyboardAction.Switch(Panels.Symbols), KeyboardAction.Return, KeyboardAction.Text("（）", true),
        ), actions)
    }

    private fun keyboard(panel: String = Panels.Chinese) = KeyboardView(context, panel, keyboardTheme(context), actions::add).apply {
        val density = resources.displayMetrics.density
        layout(0, 0, (400 * density).toInt(), (320 * density).toInt())
        render(KeyboardUiState(settings = KeyboardSettings(haptics = false)))
    }

    private fun render(view: KeyboardView): Bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also {
        view.draw(Canvas(it))
    }

    private fun KeyboardView.bounds(label: String) = keys.single { it.label == label }.bounds

    private fun KeyboardView.tap(label: String) = tap(bounds(label))

    private fun KeyboardView.tap(bounds: RectF) {
        touch(MotionEvent.ACTION_DOWN, bounds.finger(0))
        touch(MotionEvent.ACTION_UP, bounds.finger(0))
    }

    private fun RectF.finger(id: Int) = Finger(id, centerX(), centerY())

    private data class Finger(val id: Int, val x: Float, val y: Float)

    private fun KeyboardView.touch(action: Int, vararg fingers: Finger) {
        val time = SystemClock.uptimeMillis()
        val properties = Array(fingers.size) { i -> MotionEvent.PointerProperties().apply { id = fingers[i].id; toolType = MotionEvent.TOOL_TYPE_FINGER } }
        val coordinates = Array(fingers.size) { i -> MotionEvent.PointerCoords().apply { x = fingers[i].x; y = fingers[i].y; pressure = 1f; size = 1f } }
        val event = MotionEvent.obtain(time, time, action, fingers.size, properties, coordinates, 0, 0, 1f, 1f, 0, 0, 0, 0)
        try {
            assertTrue(dispatchTouchEvent(event))
        } finally {
            event.recycle()
        }
    }
}
