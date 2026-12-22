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
import android.view.View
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
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.OneHandedMode
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.PinyinChoice
import java.time.Duration

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class KeyboardViewTest {
    private val context = RuntimeEnvironment.getApplication()
    private val actions = mutableListOf<KeyboardAction>()

    private fun KeyboardView.scrollCandidates() {
        val dp = resources.displayMetrics.density
        fun swipe(start: Finger, end: Finger) {
            touch(MotionEvent.ACTION_DOWN, start)
            touch(MotionEvent.ACTION_MOVE, end)
            touch(MotionEvent.ACTION_UP, end)
        }
        swipe(Finger(0, 180 * dp, 28 * dp), Finger(0, 60 * dp, 28 * dp))
        tapControl("expand")
        swipe(Finger(0, 180 * dp, 225 * dp), Finger(0, 180 * dp, 75 * dp))
    }

    private fun KeyboardView.firstVisible(gesture: Gesture): Pair<Int, RectF> {
        val key = keys.first { it.gesture == gesture && it.action is KeyboardAction.Select }
        return (key.action as KeyboardAction.Select).index to RectF(key.bounds)
    }

    private fun scrollState() = KeyboardUiState(
        composition = Composition("shijie", candidates = (1..120).map {
            Candidate("字$it", "shi", CandidateKind.Prefix, 1, consumedUnits = 3)
        }),
        settings = KeyboardSettings(chineseMode = ChineseInputMode.QwertyQuanpin, haptics = false),
    )

    @Test fun gridAndStripRememberScrollAcrossCollapseRerankAndSegmentChoice() {
        val view = keyboard(Panels.FullPinyin)
        val state = scrollState()
        view.render(state)
        view.scrollCandidates()
        val grid = view.firstVisible(Gesture.GridScroll)
        val strip = view.firstVisible(Gesture.StripScroll)
        assertTrue(grid.first > 0 && strip.first > 0)
        view.tapControl("expand")
        view.tapControl("expand")
        assertEquals(grid, view.firstVisible(Gesture.GridScroll))
        val reranked = state.composition.copy(candidates = state.composition.candidates.reversed())
        view.render(state.copy(composition = reranked))
        assertEquals(grid, view.firstVisible(Gesture.GridScroll))
        assertEquals(strip, view.firstVisible(Gesture.StripScroll))
        view.tap(view.keys.first { it.gesture == Gesture.GridScroll && it.bounds.top > 60 }.bounds)
        assertTrue(actions.single() is KeyboardAction.Select)
        assertTrue(view.keys.any { it.gesture == Gesture.GridScroll })
        view.render(state.copy(composition = reranked.copy(preedit = "jie")))
        assertEquals(grid, view.firstVisible(Gesture.GridScroll))
        assertEquals(0, view.firstVisible(Gesture.StripScroll).first)
    }

    @Test fun partialChoiceRespectsCollapseWhileWaitingForCandidates() {
        val view = keyboard(Panels.FullPinyin)
        val state = scrollState()
        view.render(state)
        view.tapControl("expand")
        view.tap(view.keys.first { it.gesture == Gesture.GridScroll && it.bounds.top > 60 }.bounds)
        view.tapControl("expand")
        view.render(state.copy(composition = state.composition.copy(preedit = "jie")))
        assertTrue(view.keys.none { it.gesture == Gesture.GridScroll })
    }

    @Test fun changedCodeSessionOrPanelResetsBothCandidateOffsetsEvenWithIdenticalLists() {
        val state = scrollState()
        val code = state.composition
        for (change in listOf("append", "backspace", "commit", "session", "panel", "digits")) {
            val view = keyboard(if (change == "digits") Panels.Chinese else Panels.FullPinyin)
            val initial = if (change == "digits") state.copy(composition = code.copy(preedit = "81", digits = listOf(8, 1)),
                settings = KeyboardSettings(chineseMode = ChineseInputMode.T9Shuangpin)) else state
            view.render(initial)
            view.scrollCandidates()
            view.tapControl("expand")
            when (change) {
                "append" -> view.render(state.copy(composition = code.copy(preedit = "shijien")))
                "backspace" -> view.render(state.copy(composition = code.copy(preedit = "shiji")))
                "session" -> view.render(state.copy(sessionId = 2))
                "panel" -> {
                    view.finishInputView()
                    view.render(state.copy(inputVersion = 2))
                }
                "digits" -> view.render(initial.copy(composition = code.copy(preedit = "814", digits = listOf(8, 1, 4))))
                else -> {
                    view.render(state.copy(composition = Composition()))
                    view.render(state)
                }
            }
            view.tapControl("expand")
            assertEquals(change, 0, view.firstVisible(Gesture.StripScroll).first)
            assertEquals(change, 0, view.firstVisible(Gesture.GridScroll).first)
        }
    }

    @Test fun narrowChineseBodyTargetsLeaveFortyFourDpForSymbols() {
        val dp = context.resources.displayMetrics.density
        for (mode in listOf(ChineseInputMode.T9Shuangpin, ChineseInputMode.FourteenQuanpin)) {
            val view = keyboard(mode.panelId)
            for (width in listOf(320, 360, 400)) {
                view.layout(0, 0, (width * dp).toInt(), (266 * dp).toInt())
                view.render(KeyboardUiState(settings = KeyboardSettings(chineseMode = mode)))
                for (key in view.keys.filter { it.bounds.top >= 50 * dp }) {
                    assertTrue("$mode $width ${key.label}", key.bounds.width() >= 44 * dp && key.bounds.height() >= 40 * dp)
                }
            }
        }
    }

    @Test fun compositionModeAndExpandTargetsCoverEntireHeaderBesideCandidates() {
        val dp = context.resources.displayMetrics.density
        for (mode in listOf(ChineseInputMode.T9Shuangpin, ChineseInputMode.FourteenQuanpin, ChineseInputMode.QwertyQuanpin)) {
            val view = keyboard(mode.panelId)
            for (width in listOf(320, 360, 400)) {
                view.layout(0, 0, (width * dp).toInt(), (266 * dp).toInt())
                val state = scrollState()
                view.render(state.copy(settings = KeyboardSettings(chineseMode = mode),
                    composition = state.composition.copy(pinyinChoices = listOf(PinyinChoice(0, "shi")))))
                val first = view.keys.first { it.gesture == Gesture.StripScroll }
                assertEquals(0f, first.bounds.left, .01f)
                assertEquals((width - 88) * dp, first.clip!!.width(), 1f)
                for (y in 0 until 50 step 4) for (x in 0 until width step 4) {
                    val hits = view.keys.filter { it.bounds.contains(x * dp, y * dp) && it.clip?.contains(x * dp, y * dp) != false }
                    assertEquals("$width $mode ($x,$y)", 1, hits.size)
                    assertTrue(hits.single().bounds.width() >= 44 * dp && hits.single().bounds.height() >= 40 * dp)
                }
            }
        }
    }

    @Test fun fourteenScrolledStripKeepsLeadingHitAndOnlyGridReservesReadings() {
        val view = keyboard(Panels.FullPinyin)
        val dp = view.resources.displayMetrics.density
        view.layout(0, 0, (320 * dp).toInt(), (266 * dp).toInt())
        val base = scrollState()
        val choice = PinyinChoice(0, "shi")
        val state = base.copy(settings = base.settings.copy(chineseMode = ChineseInputMode.FourteenQuanpin),
            composition = base.composition.copy(pinyinChoices = listOf(choice)))
        view.render(state)
        view.scrollCandidates()
        render(view)
        val (index, bounds) = view.firstVisible(Gesture.StripScroll)
        assertTrue(index > 0 && bounds.left <= 0f && bounds.right > 0f)
        assertEquals(56 * dp, view.firstVisible(Gesture.GridScroll).second.left, .01f)
        assertTrue(view.keys.any { it.action == KeyboardAction.Lock(choice) })
        val finger = Finger(0, bounds.right / 2, 32 * dp)
        view.touch(MotionEvent.ACTION_DOWN, finger)
        view.touch(MotionEvent.ACTION_UP, finger)
        assertEquals(KeyboardAction.Select(index, state.composition.candidates[index]), actions.single())
        assertTrue(view.keys.any { it.gesture == Gesture.GridScroll })

        view.render(state.copy(composition = base.composition.copy(preedit = "jie")))
        assertEquals(0f, view.firstVisible(Gesture.GridScroll).second.left, .01f)
        assertTrue(view.keys.none { it.gesture == Gesture.SideScroll })
        view.render(state.copy(composition = state.composition.copy(preedit = "jie", candidates = emptyList())))
        assertTrue(view.keys.any { it.label == "∧" })
        assertTrue(view.keys.any { it.gesture == Gesture.SideScroll })
        view.tapControl("expand")
        assertTrue(view.keys.none { it.control == "expand" || it.gesture == Gesture.SideScroll })
        assertTrue(view.keys.any { it.action == KeyboardAction.Clear })
    }

    @Test fun fourteenKeepsScrolledPageOnReadingChangeAndExposesClearAction() {
        val view = keyboard(Panels.FullPinyin)
        val base = scrollState()
        val state = base.copy(settings = KeyboardSettings(chineseMode = ChineseInputMode.FourteenQuanpin),
            composition = base.composition.copy(pinyinChoices = listOf(PinyinChoice(0, "shi"))))
        view.render(state)
        view.scrollCandidates()
        val page = view.firstVisible(Gesture.GridScroll)
        assertTrue(page.first > 0)
        view.tap("shi")
        assertEquals(KeyboardAction.Lock(state.composition.pinyinChoices.first()), actions.single())
        assertTrue(view.keys.any { it.label == "∧" })
        view.render(state.copy(composition = state.composition.copy(locks = mapOf(0 to "shi"))))
        assertEquals(page, view.firstVisible(Gesture.GridScroll))
        val clear = view.createAccessibilityNodeInfo().actionList.single { it.label == "清空" }
        assertTrue(view.performAccessibilityAction(clear.id, null))
        assertEquals(KeyboardAction.Clear, actions.last())
        view.render(state.copy(composition = Composition()))
        assertTrue(view.keys.none { it.label == "∧" || it.label == "清空" })
        assertFalse(view.performAccessibilityAction(clear.id, null))
    }

    @Test fun middleRowEdgeTapsReachNearestLetterWithoutMovingKeycaps() {
        for (panel in listOf(Panels.FullPinyin, Panels.English)) {
            val view = keyboard(panel)
            val dp = context.resources.displayMetrics.density
            for (width in listOf(320, 400)) for (side in OneHandedMode.entries) {
                view.layout(0, 0, (width * dp).toInt(), (266 * dp).toInt())
                view.render(KeyboardUiState(settings = KeyboardSettings(chineseMode = ChineseInputMode.QwertyQuanpin,
                    haptics = false, oneHanded = side)))
                val left = if (side == OneHandedMode.Right) view.width * .18f else 0f
                val right = if (side == OneHandedMode.Left) view.width * .82f else view.width.toFloat()
                for ((letter, x) in listOf("a" to left + 1, "l" to right - 1)) {
                    val key = view.keys.single { it.label == letter }
                    assertEquals((right - left) / 10f, key.bounds.width(), .1f)
                    val point = Finger(0, x, key.bounds.centerY())
                    actions.clear()
                    view.touch(MotionEvent.ACTION_DOWN, point)
                    view.touch(MotionEvent.ACTION_UP, point)
                    assertEquals(listOf(key.action), actions)
                }
            }
        }
    }

    @Test fun middleRowGapChoosesCloserLetterEvenWhenItComesSecond() {
        for (panel in listOf(Panels.FullPinyin, Panels.English)) {
            val view = keyboard(panel)
            val a = view.bounds("a")
            val s = view.bounds("s")
            // Simulate a gap between two keycaps with overlapping touch margins.
            val gap = s.width() / 8
            a.right -= gap
            s.left += gap
            val point = Finger(0, s.left - gap / 2, s.centerY())
            actions.clear()
            view.touch(MotionEvent.ACTION_DOWN, point)
            view.touch(MotionEvent.ACTION_UP, point)
            assertEquals(listOf(view.keys.single { it.label == "s" }.action), actions)
        }
    }

    @Test fun thirdRowFunctionKeyGapsDoNotTriggerLetters() {
        for (panel in listOf(Panels.FullPinyin, Panels.English)) {
            val view = keyboard(panel)
            val shift = view.bounds("⇧")
            val delete = view.keys.single { it.action == KeyboardAction.Backspace }.bounds
            val gap = view.bounds("z").width() / 4
            shift.right -= gap
            delete.left += gap
            for (x in listOf(shift.right + gap / 2, delete.left - gap / 2)) {
                val point = Finger(0, x, shift.centerY())
                actions.clear()
                view.touch(MotionEvent.ACTION_DOWN, point)
                view.touch(MotionEvent.ACTION_UP, point)
                assertTrue(actions.isEmpty())
            }
        }
    }

    @Test fun fullPinyinEnterShowsRawLetterAction() {
        val view = keyboard(Panels.FullPinyin)
        view.render(KeyboardUiState(settings = KeyboardSettings(chineseMode = ChineseInputMode.QwertyQuanpin),
            composition = Composition(preedit = "nihao")))
        assertEquals("字母", view.keys.single { it.action == KeyboardAction.Enter }.label)
    }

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
        for ((panel, label) in listOf(Panels.Chinese to "空格", Panels.English to "␣")) {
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

    @Test fun chineseHeaderStaysFixedAndFourSideRowsFollowInput() {
        val view = keyboard()
        val idleTop = view.bounds("1").top
        assertTrue(idleTop > 0f)
        // Idle toolbar exposes settings, pure-vector mode icon, voice, and dismiss.
        assertTrue(view.keys.any { it.action == null && it.control == "mode_icon" })
        assertTrue(view.keys.any { it.action == KeyboardAction.OpenSettings })
        assertTrue(view.keys.any { it.action == KeyboardAction.DismissKeyboard })
        assertFalse(view.keys.any { it.control == "ai_badge" })
        view.render(KeyboardUiState(aiModelActive = true))
        assertFalse(view.keys.any { it.control == "ai_badge" || (it.control == "mode_icon" && it.accent) })
        // Bug #1 regression guard: left column NEVER disappears even when pinyinChoices is empty or has < 4 items!
        view.render(KeyboardUiState(Composition("12", listOf(1, 2), pinyinChoices = emptyList())))
        assertEquals(4, view.keys.filter { it.gesture == Gesture.SideScroll }.size)
        view.render(KeyboardUiState(Composition("69", listOf(6, 9), pinyinChoices = listOf(PinyinChoice(0, "mian")))))
        assertEquals(4, view.keys.filter { it.gesture == Gesture.SideScroll }.size)
        val aiCand = Candidate("挂号", "gua hao", CandidateKind.Word, 2)
        view.render(KeyboardUiState(Composition("guahao", candidates = listOf(aiCand)), aiModelActive = true, aiPromotedText = "挂号"))
        assertTrue(view.keys.any { it.label == "挂号" && it.accent })
        view.render(KeyboardUiState())
        val idleSide = view.keys.filter { it.gesture == Gesture.SideScroll }
        assertEquals(listOf("，", "。", "？", "！"), idleSide.map { it.label })
        val choices = listOf("guo", "hui", "huo", "kui", "kuo").map { PinyinChoice(0, it) }
        val state = KeyboardUiState(Composition("46", listOf(4, 6), pinyinChoices = choices))
        view.render(state)
        // P0-4: Header height stays identical when composing so key hitboxes never jump.
        assertEquals(idleTop, view.bounds("1").top)
        assertEquals(choices.take(4).map { it.spelling }, view.keys.filter { it.gesture == Gesture.SideScroll }.map { it.label })
        view.tap("kui")
        assertEquals(listOf(KeyboardAction.Lock(choices[3])), actions)
        view.render(KeyboardUiState())
        assertEquals(idleTop, view.bounds("1").top)
    }

    @Test fun tapKeySurvivesMinorThumbJitterWithoutDroppingKeystroke() {
        val view = keyboard()
        val key = view.bounds("8 tuv")
        val down = key.finger(0)
        view.touch(MotionEvent.ACTION_DOWN, down)
        // Jitter well past scaledTouchSlop while still inside the key bounds.
        view.touch(MotionEvent.ACTION_MOVE, Finger(0, down.x + 12f, down.y + 10f))
        view.touch(MotionEvent.ACTION_UP, Finger(0, down.x + 12f, down.y + 10f))
        assertEquals(listOf(KeyboardAction.Digit(8)), actions)
    }

    @Test fun customSchemePreservesT9PrimaryLabelsAndDeduplicatesFinals() {
        val view = keyboard()
        val rows = List(10) { digit ->
            when (digit) {
                2 -> org.zacard.migalaime.spi.SchemeKeyHints.Row("零 b c", "a iang ai")
                3 -> org.zacard.migalaime.spi.SchemeKeyHints.Row("d f ch", "e üe er en")
                8 -> org.zacard.migalaime.spi.SchemeKeyHints.Row("t zh sh", "un iu eng u ü ei")
                else -> org.zacard.migalaime.spi.SchemeKeyHints.Row("", "")
            }
        }
        view.render(KeyboardUiState(schemeHints = org.zacard.migalaime.spi.SchemeKeyHints(rows)))
        assertEquals("零 iang ai", view.keys.single { it.label == "2 abc" }.hint)
        assertEquals("üe er en", view.keys.single { it.label == "3 def" }.hint)
        assertEquals("ch", view.keys.single { it.label == "3 def" }.cornerHint)
        val eight = view.keys.single { it.label == "8 tuv" }
        assertEquals("zh sh", eight.cornerHint)
        assertEquals("un iu eng ü ei", eight.hint)
    }

    @Test fun incompleteSyllableShowsInitialsAndItsDigit() {
        val view = keyboard()
        view.render(KeyboardUiState(composition = Composition(preedit = "8", digits = listOf(8))))
        assertEquals("t/zh/sh", view.pendingInitialLabel)
        assertEquals(listOf("8", "t", "zh", "sh"), view.keys.filter { it.gesture == Gesture.SideScroll }.map { it.label })
        view.tap("zh")
        assertTrue(actions.isEmpty())
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun hintToggleChangesBothLabelsAndPaintedOutput() {
        val view = keyboard()
        val withHints = render(view)
        assertEquals("零 iang ai", view.keys.single { it.label == "2 abc" }.hint)
        assertEquals("ch", view.keys.single { it.label == "3 def" }.cornerHint)
        assertEquals("r", view.keys.single { it.label == "4 ghi" }.cornerHint)
        val eight = view.keys.single { it.label == "8 tuv" }
        assertEquals("zh sh", eight.cornerHint)
        assertEquals("un iu eng ü ei", eight.hint)
        assertEquals("ao uan", view.keys.single { it.label == "7 pqrs" }.hint)
        val space = view.keys.single { it.label == "空格" }
        assertEquals("", space.hint)
        assertEquals(KeyboardAction.Text(" "), space.action)
        view.render(KeyboardUiState(settings = KeyboardSettings(showKeyHints = false)))
        val withoutHints = render(view)
        assertEquals("", view.keys.single { it.label == "2" }.hint)
        assertEquals("", view.keys.single { it.label == "8" }.cornerHint)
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
        val density = view.resources.displayMetrics.density
        val candidates = (0 until 50).map {
            Candidate("候选$it", "zhou mo", if (it == 0) CandidateKind.WholeSentence else CandidateKind.Prefix, 1)
        }
        val pinyin = PinyinChoice(0, "zhou")
        view.render(KeyboardUiState(Composition("8166", listOf(8, 1, 6, 6), candidates = candidates, pinyinChoices = listOf(pinyin))))
        // Top 14dp pinyin strip is visual-only; every candidate & `[∨]` gets the full 0..50dp vertical touch hit-box
        // with zero `preedit_slot_*` touch landmines!
        val topStripCand = view.keys.first { it.gesture == Gesture.StripScroll }
        assertEquals(0f, topStripCand.bounds.top, 0.5f)
        assertEquals(50f * density, topStripCand.bounds.height(), 0.5f)
        assertFalse(view.keys.any { it.control.startsWith("preedit_slot_") })

        // Tapping in the upper 0..14dp preedit zone above Candidate #1 selects Candidate #1 cleanly,
        // even with vertical thumb roll (`dy = 12dp`)!
        val secondCand = view.keys.filter { it.gesture == Gesture.StripScroll }[1]
        val upperTap = Finger(0, secondCand.bounds.centerX(), 5f * density)
        view.touch(MotionEvent.ACTION_DOWN, upperTap)
        view.touch(MotionEvent.ACTION_MOVE, upperTap.copy(y = upperTap.y + 12f * density))
        view.touch(MotionEvent.ACTION_UP, upperTap.copy(y = upperTap.y + 12f * density))
        assertEquals(listOf(KeyboardAction.Select(1, candidates[1])), actions)
        actions.clear()

        view.tap("zhou")
        view.tap("∨")
        assertTrue(view.keys.any { it.label == "候选8" && it.gesture == Gesture.GridScroll })
        val gridCandidate = view.keys.single { it.label == "候选8" && it.gesture == Gesture.GridScroll }
        // Expanded candidate grid keeps left pinyin column (`SideScroll`) visible so user can still pick pinyin!
        assertTrue(view.keys.any { it.gesture == Gesture.SideScroll && it.label == "zhou" })
        // Horizontal thumb roll (`dx = 12dp`) on vertical GridScroll still selects the candidate cleanly
        val gridStart = gridCandidate.bounds.finger(0)
        view.touch(MotionEvent.ACTION_DOWN, gridStart)
        view.touch(MotionEvent.ACTION_MOVE, gridStart.copy(x = gridStart.x + 12f * density))
        view.touch(MotionEvent.ACTION_UP, gridStart.copy(x = gridStart.x + 12f * density))
        assertEquals(listOf(KeyboardAction.Lock(pinyin), KeyboardAction.Select(8, candidates[8])), actions)

        // 26-key FullPinyin also exposes full 50dp candidate hit-boxes and paints visual preedit cleanly
        val qwerty = keyboard(Panels.FullPinyin)
        qwerty.render(
            KeyboardUiState(
                Composition("zhoumo", candidates = candidates),
                settings = KeyboardSettings(haptics = false, chineseMode = org.zacard.migalaime.spi.ChineseInputMode.QwertyQuanpin),
            ),
        )
        render(qwerty)
        val qwertyFirst = qwerty.keys.first { it.gesture == Gesture.StripScroll }
        assertEquals(0f, qwertyFirst.bounds.top, 0.5f)
        assertEquals(50f * density, qwertyFirst.bounds.height(), 0.5f)
        assertFalse(qwerty.keys.any { it.control.startsWith("preedit_slot_") })
    }

    @Test fun expandedGridKeepsNativeOrderAndSegmentedIndices() {
        val view = keyboard(Panels.Chinese)
        val dp = view.resources.displayMetrics.density
        view.layout(0, 0, (390 * dp).toInt(), (266 * dp).toInt())
        val words = listOf(
            Candidate("回忆", "hui yi", CandidateKind.Word, 2),
            Candidate("会意", "hui yi", CandidateKind.Word, 2),
            Candidate("会议", "hui yi", CandidateKind.Word, 2),
            Candidate("回", "hui", CandidateKind.Prefix, 1),
            Candidate("扩", "kuo", CandidateKind.Extension, 2),
            Candidate("回忆录", "hui yi", CandidateKind.Word, 2),
        )
        val state = KeyboardUiState(Composition("4694", listOf(4, 6, 9, 4), candidates = words))
        view.render(state)
        view.tapControl("expand")
        assertEquals(words, view.selections(Gesture.GridScroll).map { it.candidate })
        assertEquals(words.indices.toList(), view.selections(Gesture.GridScroll).map { it.index })
        assertEquals(50 * dp, view.keys.first { it.gesture == Gesture.GridScroll }.bounds.top, 0.5f)
    }

    private fun KeyboardView.selections(gesture: Gesture) = keys.filter { it.gesture == gesture }
        .mapNotNull { it.action as? KeyboardAction.Select }

    private fun KeyboardView.tapControl(control: String) = tap(keys.single { it.control == control }.bounds)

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

    @Test fun swipeUpCommitsSecondaryDigitAndOneHandedAndEditPanelsRenderCleanly() {
        actions.clear()
        val en = keyboard(Panels.English)
        val qBounds = en.bounds("q")
        val density = en.resources.displayMetrics.density
        val start = qBounds.finger(0)
        en.touch(MotionEvent.ACTION_DOWN, start)
        en.touch(MotionEvent.ACTION_MOVE, start.copy(y = start.y - 30 * density))
        en.touch(MotionEvent.ACTION_UP, start.copy(y = start.y - 30 * density))
        assertEquals(listOf(KeyboardAction.Text("1")), actions)

        // One-handed mode renders expand gutter button and keeps all keys inside bounds
        val oneHand = keyboard(Panels.Chinese)
        oneHand.render(
            KeyboardUiState(
                settings = KeyboardSettings(
                    haptics = false,
                    oneHanded = org.zacard.migalaime.spi.OneHandedMode.Left,
                ),
            ),
        )
        assertTrue(oneHand.keys.any { it.control == "one_handed_expand" })
        render(oneHand)

        // Edit & Phrases panels render cleanly without throwing
        val edit = keyboard(Panels.Edit)
        assertTrue(edit.keys.any { it.label == "全选" })
        render(edit)
        val phrases = keyboard(Panels.Phrases)
        assertTrue(phrases.keys.any { it.control == "phrase_item" })
        render(phrases)

        // T9 right column replaces duplicate voice key with `清空` (`Clear`), balances side columns, and restores 266dp height
        assertEquals(266, KEYBOARD_HEADER_DP + KEYBOARD_BODY_DP)
        val zh = keyboard(Panels.Chinese)
        assertEquals(1, zh.keys.count { it.label == "🎤" })
        val clearKey = zh.keys.single { it.label == "清空" && it.control == "clear_key" }
        assertEquals(KeyboardAction.Clear, clearKey.action)
        assertTrue("Right column should be balanced (~16.4% width)", clearKey.bounds.width() in (zh.width * 0.16f)..(zh.width * 0.17f))
        val leftSideKey = zh.keys.first { it.gesture == Gesture.SideScroll }
        assertTrue("Left column should be balanced (~15.8% width)", leftSideKey.bounds.width() in (zh.width * 0.155f)..(zh.width * 0.165f))

        // Post-commit predictions bar renders `SelectPrediction` items and clears via `清空`
        actions.clear()
        zh.render(
            KeyboardUiState(
                predictions = listOf("挂号", "看病", "检查"),
                aiModelActive = true,
                aiPromotedText = "挂号",
                settings = KeyboardSettings(haptics = false),
            ),
        )
        assertTrue(zh.keys.any { it.label == "挂号" && it.accent && it.action == KeyboardAction.SelectPrediction("挂号") })
        zh.tap("挂号")
        zh.tap("清空")
        assertEquals(listOf(KeyboardAction.SelectPrediction("挂号"), KeyboardAction.Clear), actions)
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun dynamicReturnLabelsAndImmersiveVoicePanelAndSpacebarHoldVoiceWorkCleanly() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val zh = KeyboardView(activity, Panels.Chinese, keyboardTheme(activity), actions::add).apply {
            activity.setContentView(this)
            val density = resources.displayMetrics.density
            layout(0, 0, (400 * density).toInt(), (320 * density).toInt())
            render(KeyboardUiState(settings = KeyboardSettings(haptics = false)))
        }
        // Idle multi-line default shows "换行" with non-accent gray function surface (`accent == false`)
        val idleEnter = zh.keys.single { it.action == KeyboardAction.Enter }
        assertEquals("换行", idleEnter.label)
        assertFalse(idleEnter.accent)
        val newlineBmp = render(zh)
        val enterSampleX = (idleEnter.bounds.left + 8 * zh.resources.displayMetrics.density).toInt()
        val enterSampleY = (idleEnter.bounds.top + 8 * zh.resources.displayMetrics.density).toInt()
        val graySurfacePixel = newlineBmp.getPixel(enterSampleX, enterSampleY)

        // Composing state switches Return key to "确定" with blue primary accent (`accent == true`)
        zh.render(KeyboardUiState(composition = Composition(preedit = "81", digits = listOf(8, 1)), settings = KeyboardSettings(haptics = false)))
        val composingEnter = zh.keys.single { it.action == KeyboardAction.Enter }
        assertEquals("确定", composingEnter.label)
        assertTrue(composingEnter.accent)
        val confirmBmp = render(zh)
        assertTrue(graySurfacePixel != confirmBmp.getPixel(enterSampleX, enterSampleY))

        // Editor action "发送" uses blue primary accent when idle
        zh.render(KeyboardUiState(enterLabel = "发送", settings = KeyboardSettings(haptics = false)))
        val sendEnter = zh.keys.single { it.action == KeyboardAction.Enter }
        assertEquals("发送", sendEnter.label)
        assertTrue(sendEnter.accent)
        assertEquals(confirmBmp.getPixel(enterSampleX, enterSampleY), render(zh).getPixel(enterSampleX, enterSampleY))

        // Immersive Voice Panel hides normal keys, eliminates duplicate "✕", and exposes 3 clear action buttons
        zh.render(
            KeyboardUiState(
                voiceStatus = "正在录音 · 点麦克风结束",
                voiceRecording = true,
                voiceLevel = 5400,
                settings = KeyboardSettings(haptics = false),
            ),
        )
        assertFalse(zh.keys.any { it.label == "✕" })
        assertFalse(zh.keys.any { it.action is KeyboardAction.Digit })
        assertEquals(3, zh.keys.size)
        assertTrue(zh.keys.any { it.control == "voice_panel_cancel" && it.label == "取消" })
        assertTrue(zh.keys.any { it.control == "voice_panel_primary" && it.label == "🎤" })
        assertTrue(zh.keys.any { it.control == "voice_panel_back" && it.label == "返回键盘" })
        val primaryVoiceBtn = zh.keys.single { it.control == "voice_panel_primary" }
        assertTrue("Voice bottom buttons should be enlarged (~66dp outer / ~60dp inner)", primaryVoiceBtn.bounds.height() >= 60f * zh.resources.displayMetrics.density)
        render(zh)
        actions.clear()
        zh.tap("取消")
        assertEquals(listOf(KeyboardAction.VoiceCancel), actions)

        // Long-press Spacebar when idle triggers Push-to-Talk (`VoiceDown` + `VoiceHold` -> `VoiceRelease`) without inserting space
        actions.clear()
        zh.render(KeyboardUiState(settings = KeyboardSettings(haptics = false)))
        val space = zh.bounds("空格").finger(0)
        zh.touch(MotionEvent.ACTION_DOWN, space)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(260))
        assertEquals(listOf(KeyboardAction.VoiceDown, KeyboardAction.VoiceHold), actions)
        zh.touch(MotionEvent.ACTION_UP, space)
        assertEquals(listOf(KeyboardAction.VoiceDown, KeyboardAction.VoiceHold, KeyboardAction.VoiceRelease), actions)

        // Long-press Spacebar while composing does NOT trigger voice
        actions.clear()
        zh.render(KeyboardUiState(composition = Composition(preedit = "81", digits = listOf(8, 1)), settings = KeyboardSettings(haptics = false)))
        val composingSpace = zh.bounds("空格").finger(0)
        zh.touch(MotionEvent.ACTION_DOWN, composingSpace)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(260))
        zh.touch(MotionEvent.ACTION_UP, composingSpace)
        assertEquals(listOf(KeyboardAction.Text(" ")), actions)
    }

    @Test
    fun unifiedBottomRowMaintainsExactRelativeOrderAndThumbToggleCoordinatesAcrossPanels() {
        val zhT9 = keyboard(Panels.Chinese)
        val zhQwerty = keyboard(Panels.FullPinyin).also {
            it.render(KeyboardUiState(settings = KeyboardSettings(haptics = false, chineseMode = org.zacard.migalaime.spi.ChineseInputMode.QwertyQuanpin)))
        }
        val enQwerty = keyboard(Panels.English)
        val numPad = keyboard(Panels.Number)
        val symPad = keyboard(Panels.Symbols)
        val density = zhT9.resources.displayMetrics.density

        fun bottomRowSummary(view: KeyboardView): List<Key> {
            val bottomY = view.height - 12 * density
            return view.keys
                .filter { it.bounds.top < bottomY && it.bounds.bottom >= bottomY && it.action != null }
                .sortedBy { it.bounds.left }
        }

        val t9Row = bottomRowSummary(zhT9)
        val qwertyCnRow = bottomRowSummary(zhQwerty)
        val qwertyEnRow = bottomRowSummary(enQwerty)

        assertEquals(listOf("123", "符", "空格", "中 / 英", "换行"), t9Row.map { it.label })
        assertEquals(listOf("123", "符", "空格", "中 / 英", "换行"), qwertyCnRow.map { it.label })
        assertEquals(listOf("123", "符", "␣", "中 / 英", "换行"), qwertyEnRow.map { it.label })

        // Every bottom-row slot shares exact horizontal hit-zones across T9 Chinese, 26-key Chinese, and 26-key English
        for (slot in 0 until 5) {
            assertEquals("Slot $slot left mismatch T9 vs 26-CN", t9Row[slot].bounds.left, qwertyCnRow[slot].bounds.left, 0.5f)
            assertEquals("Slot $slot right mismatch T9 vs 26-CN", t9Row[slot].bounds.right, qwertyCnRow[slot].bounds.right, 0.5f)
            assertEquals("Slot $slot left mismatch T9 vs 26-EN", t9Row[slot].bounds.left, qwertyEnRow[slot].bounds.left, 0.5f)
            assertEquals("Slot $slot right mismatch T9 vs 26-EN", t9Row[slot].bounds.right, qwertyEnRow[slot].bounds.right, 0.5f)
            assertTrue("Slot $slot comfortable touch width", t9Row[slot].bounds.width() >= 44 * density)
        }

        // Thumb-toggle invariant: tapping the exact same (x, y) pixel toggles Chinese <-> English without jumping!
        actions.clear()
        val langCenter = RectF(t9Row[3].bounds)
        zhT9.tap(langCenter)
        enQwerty.tap(langCenter)
        zhQwerty.tap(langCenter)
        enQwerty.tap(langCenter)
        assertEquals(
            listOf(
                KeyboardAction.Switch(Panels.English),
                KeyboardAction.Switch(Panels.Chinese),
                KeyboardAction.Switch(Panels.English),
                KeyboardAction.Switch(Panels.Chinese),
            ),
            actions,
        )

        // Number & Symbol round-trip invariant: [123] <-> Number [返回] and [符] <-> Symbols [返回] share exact coordinates
        actions.clear()
        val numCenter = RectF(t9Row[0].bounds)
        val symCenter = RectF(t9Row[1].bounds)
        enQwerty.tap(numCenter)
        numPad.tap(numCenter)
        enQwerty.tap(symCenter)
        symPad.tap(symCenter)
        assertEquals(
            listOf(
                KeyboardAction.Switch(Panels.Number),
                KeyboardAction.Return,
                KeyboardAction.Switch(Panels.Symbols),
                KeyboardAction.Return,
            ),
            actions,
        )

        // Quick `,` and `.` remain accessible via swipe-up on [符] and [中 / 英] in English without shifting keys
        actions.clear()
        val symFinger = symCenter.finger(0)
        enQwerty.touch(MotionEvent.ACTION_DOWN, symFinger)
        enQwerty.touch(MotionEvent.ACTION_MOVE, symFinger.copy(y = symFinger.y - 28 * density))
        enQwerty.touch(MotionEvent.ACTION_UP, symFinger.copy(y = symFinger.y - 28 * density))
        val langFinger = langCenter.finger(0)
        enQwerty.touch(MotionEvent.ACTION_DOWN, langFinger)
        enQwerty.touch(MotionEvent.ACTION_MOVE, langFinger.copy(y = langFinger.y - 28 * density))
        enQwerty.touch(MotionEvent.ACTION_UP, langFinger.copy(y = langFinger.y - 28 * density))
        assertEquals(listOf(KeyboardAction.Text(","), KeyboardAction.Text(".")), actions)

        // English panel swaps top toolbar to Candidate Strip & Expand Grid when English prefix composition is active
        actions.clear()
        val enCands = listOf(
            Candidate("hel", "@en", CandidateKind.Prefix, 1),
            Candidate("hello", "@en", CandidateKind.Word, 1),
            Candidate("help", "@en", CandidateKind.Word, 1),
            Candidate("health", "@en", CandidateKind.Word, 1, corrected = true),
        )
        enQwerty.render(KeyboardUiState(composition = Composition(preedit = "hel", candidates = enCands), settings = KeyboardSettings(haptics = false)))
        assertTrue(enQwerty.keys.any { it.label == "hello" && it.gesture == Gesture.StripScroll })
        assertTrue(enQwerty.keys.any { it.label == "health" && it.typoHighlight })
        enQwerty.tap("∨")
        val gridHello = enQwerty.keys.single { it.label == "hello" && it.gesture == Gesture.GridScroll }
        enQwerty.tap(gridHello.bounds)
        assertEquals(listOf(KeyboardAction.Select(1, enCands[1])), actions)
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun expandedSmallKeyboardWrapsLongCandidatesAndScrollsToOriginalLastIndex() {
        val view = keyboard(Panels.FullPinyin)
        val dp = view.resources.displayMetrics.density
        view.layout(0, 0, (280 * dp).toInt(), (240 * dp).toInt())
        val long = Candidate("完整候选文字".repeat(12), "shi", CandidateKind.Word, 1)
        val candidates = listOf(long) + (1..319).map { long.copy(text = "字$it") }
        view.render(KeyboardUiState(composition = Composition("shi", candidates = candidates)))
        val headerBefore = view.keys.filter { it.gesture == Gesture.StripScroll }
        view.tap("∨")
        val longKey = view.keys.first { it.action == KeyboardAction.Select(0, long) && it.gesture == Gesture.GridScroll }
        assertEquals(280 * dp, longKey.bounds.width(), 1f)
        assertTrue(longKey.bounds.height() > 42 * dp)
        assertEquals(headerBefore, view.keys.filter { it.gesture == Gesture.StripScroll })
        render(view)
        val longTap = Finger(0, longKey.bounds.centerX(), 100 * dp)
        view.touch(MotionEvent.ACTION_DOWN, longTap)
        view.touch(MotionEvent.ACTION_UP, longTap)
        assertEquals(KeyboardAction.Select(0, long), actions.single())
        assertFalse(view.keys.any { it.gesture == Gesture.GridScroll })
        view.tap("∨")
        val start = Finger(0, 126 * dp, 200 * dp)
        val end = start.copy(y = start.y - 6000 * dp)
        view.touch(MotionEvent.ACTION_DOWN, start)
        view.touch(MotionEvent.ACTION_MOVE, end)
        view.touch(MotionEvent.ACTION_UP, end)
        val last = view.keys.single { it.action == KeyboardAction.Select(319, candidates.last()) }
        view.tap(last.bounds)
        assertEquals(KeyboardAction.Select(319, candidates.last()), actions.last())
        assertFalse(view.keys.any { it.gesture == Gesture.GridScroll })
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
