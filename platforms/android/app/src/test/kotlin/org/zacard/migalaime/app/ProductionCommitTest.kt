package org.zacard.migalaime.app

import android.graphics.RectF
import android.os.Build
import android.os.Looper
import android.os.SystemClock
import android.text.InputFilter
import android.text.InputType
import android.view.MotionEvent
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.TextAttribute
import android.widget.EditText
import org.junit.Assert.assertNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.OneHandedMode
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.MigalaNative
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class ProductionLegacyCommitTest : ProductionCommitTest()

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
open class ProductionCommitTest {
    @Test fun keyboardBodyHitMapPreservesCapsAndChoosesNearestLetterInGaps() = Harness().use { h ->
        val prefs = ImePreferences(RuntimeEnvironment.getApplication())
        val dp = h.view.resources.displayMetrics.density
        for (mode in listOf(ChineseInputMode.T9Shuangpin, ChineseInputMode.FourteenXiaohe,
            ChineseInputMode.Xiaohe, ChineseInputMode.QwertyQuanpin)) {
            prefs.setChineseMode(mode)
            for (width in listOf(320, 360, 400)) for (hand in OneHandedMode.entries) {
                prefs.setOneHanded(hand)
                h.open(widthDp = width)
                when (mode) {
                    ChineseInputMode.T9Shuangpin -> h.typePhrase()
                    ChineseInputMode.FourteenXiaohe -> h.code("vsgo")
                    else -> h.tap("s")
                }
                val view = h.view.getChildAt(0)
                val hit = view.javaClass.getDeclaredMethod("keyAt", Float::class.javaPrimitiveType,
                    Float::class.javaPrimitiveType).apply { isAccessible = true }
                val body = h.keys().filter { h.bounds(it).top >= 50 * dp }.associateWith(h::bounds)
                val letters = body.filterKeys { key ->
                    val action = ReflectionHelpers.getField<KeyboardAction?>(key, "action")
                    !mode.isFourteen && action is KeyboardAction.Pinyin && action.letter.isLetter()
                }
                val caps = letters.mapValues { RectF(it.value).apply { inset(2.6f * dp, 3.2f * dp) } }
                fun sample(x: Float, y: Float) {
                    val cell = body.entries.firstOrNull { it.value.contains(x, y) }?.key
                    val actual = hit.invoke(view, x, y)
                    val point = "$mode $hand ${width}dp ($x,$y)"
                    assertTrue(point, actual != null)
                    if (cell != null && (cell !in letters || caps.getValue(cell).contains(x, y))) {
                        assertTrue(point, actual === cell)
                    } else {
                        fun distance(rect: RectF): Float {
                            val dx = rect.centerX() - x
                            val dy = rect.centerY() - y
                            return dx * dx + dy * dy
                        }
                        val nearest = letters.values.minOf(::distance)
                        assertEquals(point, nearest, distance(letters.getValue(checkNotNull(actual))), .01f)
                    }
                }
                for (y in 50 until 266 step 4) {
                    for (x in 0 until width step 4) sample(x * dp, y * dp)
                    sample(width * dp - .5f, y * dp)
                }
            }
        }
    }

    @Test fun fourteenArrowLocksReadingAndLeadingHeaderTapCommitsFirstCandidate() = Harness().use { h ->
        val prefs = ImePreferences(RuntimeEnvironment.getApplication())
        val dp = h.view.resources.displayMetrics.density
        for (mode in listOf(ChineseInputMode.FourteenQuanpin, ChineseInputMode.FourteenXiaohe)) {
            prefs.setChineseMode(mode)
            for (width in listOf(320, 360, 400)) for (hand in OneHandedMode.entries) {
                prefs.setOneHanded(hand)
                h.open(widthDp = width, learn = false)
                h.tap("BN")
                if (mode.isShuangpin14) {
                    assertTrue(h.state().composition.pinyinChoices.isEmpty())
                    h.tap("∨")
                    assertTrue(h.keys().none { ReflectionHelpers.getField<KeyboardAction?>(it, "action") is KeyboardAction.Lock })
                    h.tap("∧")
                }
                h.tap("UI")
                val left = if (hand == OneHandedMode.Right) h.view.width * .18f else 0f
                for (label in listOf("∨", "∧", "∨")) {
                    val arrow = h.rect(label)
                    assertEquals(44 * dp, arrow.width(), .01f)
                    assertEquals(50 * dp, arrow.height(), .01f)
                    val first = h.keys().first { ReflectionHelpers.getField<Any>(it, "gesture").toString() == "StripScroll" }
                    assertEquals(left, h.bounds(first).left, .01f)
                    h.tap(label)
                }
                h.tap("ni") { ReflectionHelpers.getField<KeyboardAction?>(it, "action") is KeyboardAction.Lock }
                assertEquals("ni", h.state().composition.locks[0])
                assertTrue(h.keys().any { h.label(it) == "∧" })
                h.tap("∧")
                assertTrue(h.keys().any { h.label(it) == "∨" })
                assertEquals(0, h.input.dispatched)
                val word = h.state().composition.candidates.first().text
                h.touch(MotionEvent.ACTION_DOWN, left + 2 * dp, 5 * dp)
                h.touch(MotionEvent.ACTION_UP, left + 2 * dp, 5 * dp)
                h.drain()
                assertEquals("abcde${word}f", h.edit.text.toString())
                assertEquals(1, h.input.dispatched)
                assertEquals(266 * dp, h.view.height.toFloat(), 1f)
            }
        }
    }

    @Test fun fourteenConsecutiveReadingsAndClearStayInTheSameSession() = Harness().use { h ->
        h.start14()
        for (key in listOf("BN", "UI", "GH", "CV", "∨")) h.tap(key)
        for (slot in 0..1) {
            val choice = h.state().composition.pinyinChoices.first()
            assertEquals(slot, choice.slot)
            h.tap(choice.spelling) {
                ReflectionHelpers.getField<KeyboardAction?>(it, "action") == KeyboardAction.Lock(choice)
            }
            assertEquals(choice.spelling, h.state().composition.locks[slot])
            assertTrue(h.keys().any { h.label(it) == "∧" })
            assertTrue(h.keys().none { h.label(it) == "BN" })
        }
        h.tap("清空")
        h.unchanged("")
        assertTrue(h.state().composition.locks.isEmpty())
        assertTrue(h.state().composition.pinyinChoices.isEmpty())
        assertTrue(h.state().composition.candidates.isEmpty())
        assertTrue(h.keys().any { h.label(it) == "BN" })
        h.code("nihc")
        h.tap("∨")
        h.tap("你")
        assertEquals("hc", h.state().composition.preedit)
        assertTrue(h.keys().any { h.label(it) == "∧" })
        h.tap("好")
        assertEquals("abcde你好f", h.edit.text.toString())
        assertTrue(h.keys().none { h.label(it) == "∧" })
    }

    @Test fun symbolsFollowSourceOnlyOnEntry() = Harness().use { h ->
        h.start14()
        val observed = mutableListOf<String>()
        fun recordPage() {
            observed += h.label(h.keys().single {
                ReflectionHelpers.getField<String>(it, "control").startsWith("tab") && ReflectionHelpers.getField<Boolean>(it, "accent")
            })
        }
        h.tap("符")
        recordPage()
        h.tap("英文半角")
        h.tap(".")
        h.coordinator.refresh()
        recordPage()
        h.tap("返回")
        h.tap("123")
        h.tap("符")
        recordPage()
        h.tap("返回")
        h.tap("返回")
        h.tap("中 / 英")
        h.tap("符")
        recordPage()
        h.tap("中文常用")
        h.tap("！")
        recordPage()
        h.tap("成对括号")
        h.tap("（）")
        recordPage()
        h.tap("123")
        h.tap("符")
        recordPage()
        repeat(3) { h.tap("返回") }
        h.tap("123")
        h.tap("符")
        recordPage()
        repeat(2) { h.tap("返回") }
        h.tap("中 / 英")
        h.tap("符")
        recordPage()
        println("symbols: $observed")
        assertEquals(listOf("中文常用", "英文半角", "中文常用", "英文半角", "中文常用", "成对括号", "英文半角", "英文半角", "中文常用"), observed)
    }

    @Test fun symbolsResolveAfterQueuedEdits() = Harness().use { h ->
        h.start14()
        h.input.targetEditor = h.edit
        h.tap("符")
        h.delayed {
            h.coordinator.accept(KeyboardAction.Text("23"))
            h.tap("。", awaitUpdate = false)
            h.coordinator.accept(KeyboardAction.Text("14"))
        }
        assertEquals("abcde23.14f", h.edit.text.toString())
        h.delayed {
            h.tap("。", awaitUpdate = false)
            h.edit.setSelection(5)
        }
        assertEquals("abcde。23.14f", h.edit.text.toString())
        h.edit.setSelection(8)
        h.coordinator.accept(KeyboardAction.Text("。", verbatim = true))
        h.drain()
        assertEquals("abcde。23。.14f", h.edit.text.toString())
    }

    @Test fun symbolsUseOnlyAdjacentDecimalDigits() = Harness().use { h ->
        h.start14()
        h.input.targetEditor = h.edit
        h.tap("符")
        val ordinary = listOf("", "中", "3 ", "9.", "①", "Ⅲ", "²", "½", "三", "3️⃣", "😀")
        val decimal = listOf("0", "019", "３", "١", "४", "𝟛", "😀９")
        val samples = ordinary + decimal
        val observed = samples.map { prefix ->
            h.edit.setText(prefix + "乙")
            h.edit.setSelection(prefix.length)
            h.tap("。")
            h.edit.text.toString()
        }
        println("periods: $observed")
        assertEquals(ordinary.map { it + "。乙" } + decimal.map { it + ".乙" }, observed)
    }

    @Test fun symbolsFullWidthBurstAndCaret() = Harness().use { h ->
        h.start14()
        h.input.targetEditor = h.edit
        h.tap("符")
        h.delayed {
            h.coordinator.accept(KeyboardAction.Text("３"))
            h.tap("。", awaitUpdate = false)
            h.coordinator.accept(KeyboardAction.Text("１"))
            h.coordinator.accept(KeyboardAction.Text("４"))
        }
        val burst = h.edit.text.toString()
        h.edit.setText("甲３乙")
        h.edit.setSelection(1)
        h.delayed {
            h.tap("。", awaitUpdate = false)
            h.edit.setSelection(2)
        }
        val moved = h.edit.text.toString()
        println("Full-width burst $burst, moved caret $moved")
        assertEquals("abcde３.１４f", burst)
        assertEquals("甲３.乙", moved)
    }

    @Test fun symbolsDecimalThroughKeyboardAndCursor() = Harness().use { h ->
        for (mode in listOf(ChineseInputMode.T9Shuangpin, ChineseInputMode.FourteenXiaohe,
                ChineseInputMode.Xiaohe, ChineseInputMode.QwertyQuanpin)) {
            h.start14(mode)
            h.input.targetEditor = h.edit
            h.tap("123")
            h.tap("3")
            h.tap("返回")
            h.swipeUp("中 / 英")
            h.tap("123")
            h.tap("1")
            h.tap("4")
            h.tap("返回")
            assertEquals("abcde3.14f", h.edit.text.toString())
            when (mode) {
                ChineseInputMode.T9Shuangpin -> h.tap("。")
                ChineseInputMode.QwertyQuanpin -> h.swipeUp("中 / 英")
                else -> h.swipeUp("，")
            }
            assertEquals("abcde3.14.f", h.edit.text.toString())
            h.edit.setSelection(5)
            h.swipeUp("中 / 英")
            assertEquals("abcde。3.14.f", h.edit.text.toString())
            println("$mode: ${h.edit.text}")
        }
    }

    @Test fun symbolsHandleMissingAndPrivateContext() = Harness().use { h ->
        h.start14()
        h.edit.setText("3")
        h.edit.setSelection(1)
        h.input.missingContext = true
        h.tap("符")
        h.tap("。")
        assertEquals("3。", h.edit.text.toString())
        h.edit.setSelection(1)
        h.input.throwOnContext = true
        h.tap("。")
        assertEquals("3。。", h.edit.text.toString())
        h.open(password = true)
        h.tap("符")
        assertTrue(h.keys().any { h.label(it) == "." })
        h.tap("中文常用")
        h.tap("。")
        assertEquals(0, h.input.contextReads)
    }

    @Test fun symbolsPreserveSinglePastedPeriod() = Harness().use { h ->
        h.start14()
        h.input.targetEditor = h.edit
        h.edit.setText("3")
        h.edit.setSelection(1)
        h.coordinator.start(EditorActionBridge({ h.input }, EditorRoute.from(EditorInfo().apply {
            inputType = InputType.TYPE_CLASS_TEXT
        })), clipboardSnippet = "。")
        h.drain()
        h.coordinator.accept(KeyboardAction.PasteClipboard)
        assertEquals("3。", h.edit.text.toString())
        h.edit.setText("３")
        h.edit.setSelection(1)
        h.coordinator.commitDictation("。中")
        assertEquals("３。中", h.edit.text.toString())
        h.edit.setSelection(1)
        h.tap("符")
        h.tap("成对括号")
        h.tap("（）")
        assertEquals("３（）。中", h.edit.text.toString())
    }

    @Test fun wholeFinalAcceptsBothReadingsAcrossTheKey() = Harness().use { h ->
        ImePreferences(h.service).preferences.edit().putBoolean(ImePreferences.WholeFinals, true).apply()
        h.start14()
        for (part in listOf(.08f, .50f, .92f)) {
            h.open(widthDp = 280)
            h.tap("BN", swipe = -1)
            fun finals() = ReflectionHelpers.getField<String>(h.keys().single { h.label(it) == "GH" }, "hint")
            assertEquals("eng ang", finals())
            assertTrue(ReflectionHelpers.getField<Boolean>(h.keys().single { h.label(it) == "GH" }, "showingFinals"))
            val key = h.rect("GH")
            val x = key.left + key.width() * part
            h.touch(MotionEvent.ACTION_DOWN, x, key.centerY())
            h.touch(MotionEvent.ACTION_UP, x, key.centerY())
            h.drain()
            assertEquals("bG", h.state().composition.preedit)
            val readings = h.state().composition.pinyinChoices.map { it.spelling }
            assertTrue(readings.containsAll(listOf("beng", "bang")))
            assertTrue(h.keys().none { ReflectionHelpers.getField<Boolean>(it, "showingFinals") })
            h.tap("⌫")
            assertEquals("eng ang", finals())
            h.tap("GH", swipe = 1)
            assertEquals("bh", h.state().composition.preedit)
        }
    }

    @Test fun reversedCursorCallbacksProtectNewInput() = Harness().use { h ->
        h.start14()
        val move = checkNotNull(h.coordinator.beginCursorDrag())
        assertTrue(move(-1) && move(1))
        assertEquals(5, h.edit.selectionStart)
        h.code("n")
        h.selectionCallback(5, 4, -1, -1)
        h.selectionCallback(4, 5, -1, -1)
        h.unchanged("n")
        h.edit.setSelection(4)
        h.selectionCallback(5, 4, -1, -1)
        assertTrue(!h.state().composition.active)
    }

    @Test fun editDragTracksGraphemesAndRejectsStalePositions() = Harness().use { h ->
        h.start14()
        val family = "👨‍👩‍👧‍👦"
        val prefix = "中文a".repeat(1500)
        val text = prefix + family + "e\u0301🇨🇳终"
        h.edit.setText(text)
        h.edit.setSelection(prefix.length)
        val move = checkNotNull(h.coordinator.beginCursorDrag())
        assertTrue(move(1))
        val end = prefix.length + family.length
        assertEquals(end, h.edit.selectionStart)
        assertTrue(move(2))
        assertEquals(end + 6, h.edit.selectionStart)
        h.selectionCallback(prefix.length, end, -1, -1)
        h.selectionCallback(end, end + 6, -1, -1)
        assertTrue(move(-3))
        assertEquals(prefix.length, h.edit.selectionStart)
        h.edit.setSelection(1, 4)
        assertTrue(!move(-1))
        assertTrue(checkNotNull(h.coordinator.beginCursorDrag())(1))
        assertEquals(4, h.edit.selectionStart)
        h.edit.setSelection(1, 4)
        val left = checkNotNull(h.coordinator.beginCursorDrag())
        assertTrue(left(-5))
        assertEquals(0, h.edit.selectionStart)
        assertTrue(left(1))
        assertEquals(1, h.edit.selectionStart)
        assertEquals(text, h.edit.text.toString())
        h.open()
        assertTrue(!left(1))
        assertEquals(5, h.edit.selectionStart)
        h.delayed {
            h.code("ni", wait = false)
            assertNull(h.coordinator.beginCursorDrag())
        }
        assertNull(h.coordinator.beginCursorDrag())
        h.unchanged("ni")
    }

    @Test fun toolbarTapHoldCancelAndReversal() = Harness().use { h ->
        h.start14()
        val activity = Robolectric.buildActivity(android.app.Activity::class.java).setup()
        try {
            activity.get().setContentView(h.view)
            h.drain()
            val clock = shadowOf(Looper.getMainLooper())
            val down = RectF(h.rect("编辑"))
            val density = h.view.resources.displayMetrics.density
            fun event(action: Int, dx: Int) = h.touch(action, down.centerX() + dx * density, down.centerY() + 90 * density)
            h.event(MotionEvent.ACTION_DOWN, down)
            clock.idleFor(350, TimeUnit.MILLISECONDS)
            event(MotionEvent.ACTION_MOVE, -12)
            assertEquals(5, h.edit.selectionStart)
            event(MotionEvent.ACTION_MOVE, -39)
            assertEquals(2, h.edit.selectionStart)
            event(MotionEvent.ACTION_MOVE, -13)
            assertEquals(4, h.edit.selectionStart)
            event(MotionEvent.ACTION_UP, -13)
            h.drain()
            assertEquals("abcdef", h.edit.text.toString())
            h.event(MotionEvent.ACTION_DOWN, down)
            clock.idleFor(350, TimeUnit.MILLISECONDS)
            h.event(MotionEvent.ACTION_POINTER_DOWN, down)
            event(MotionEvent.ACTION_MOVE, -39)
            event(MotionEvent.ACTION_UP, -39)
            assertEquals(4, h.edit.selectionStart)
            h.event(MotionEvent.ACTION_DOWN, down)
            clock.idleFor(350, TimeUnit.MILLISECONDS)
            h.event(MotionEvent.ACTION_UP, down)
            h.event(MotionEvent.ACTION_DOWN, down)
            clock.idleFor(349, TimeUnit.MILLISECONDS)
            h.event(MotionEvent.ACTION_UP, down)
            h.drain()
            assertTrue(h.keys().any { h.label(it) == "行首" })
        } finally {
            activity.pause().stop().destroy()
        }
    }

    @Test fun pendingFirstFrameCannotRebaseReleasedChoice() = Harness().use { h ->
        h.start14()
        val activity = Robolectric.buildActivity(android.app.Activity::class.java).setup()
        try {
            activity.get().setContentView(h.view)
            h.drain()
            val child = h.view.getChildAt(0)
            assertTrue(child.isAttachedToWindow)
            val clock = shadowOf(Looper.getMainLooper())
            for (learn in listOf(true, false)) for (end in listOf(5, 1, 4)) {
                h.open(widthDp = 320, learn = learn)
                h.delayed {
                    h.code("ni", wait = false)
                    h.event(MotionEvent.ACTION_DOWN, h.rect("AS"))
                    clock.idleFor(350, TimeUnit.MILLISECONDS)
                    val choices = ReflectionHelpers.getField<List<Any>>(h.press(), "choices")
                    val target = h.bounds(choices.single { h.label(it) == "A" })
                    h.event(MotionEvent.ACTION_MOVE, target)
                    h.event(MotionEvent.ACTION_UP, target)
                    if (end != 5) h.edit.setSelection(1, end)
                }
                assertEquals(if (end == 5) "abcde你Af" else "abcdef", h.edit.text.toString())
                assertEquals(if (end == 5) 1 else 0, h.input.dispatched)
            }
            for (previous in listOf("fresh", "delete", "movement")) {
                h.open(widthDp = 320, learn = false)
                if (previous == "delete") h.tap("⌫")
                if (previous == "movement") {
                    h.edit.setSelection(2)
                    h.selectionCallback(5, 2, -1, -1)
                }
                val original = h.edit.text.toString()
                val down = h.rect("AS")
                h.event(MotionEvent.ACTION_DOWN, down)
                clock.idleFor(250, TimeUnit.MILLISECONDS)
                h.edit.setSelection(1, 4)
                clock.idleFor(100, TimeUnit.MILLISECONDS)
                assertNull(ReflectionHelpers.getField<Any?>(child, "press"))
                h.event(MotionEvent.ACTION_UP, down)
                h.drain()
                assertEquals(original, h.edit.text.toString())
                assertEquals(0, h.input.dispatched)
                h.hold("AS", "A")
                assertEquals(original.replaceRange(1, 4, "A"), h.edit.text.toString())
                assertEquals(1, h.input.dispatched)
            }
        } finally {
            activity.pause().stop().destroy()
        }
    }

    @Test fun confirmedWritesAdvanceOnlyContiguousPendingChoices() = Harness().use { h ->
        for (learn in listOf(true, false)) {
            h.start14()
            h.open(widthDp = 320, learn = learn)
            h.code("nihc")
            h.delayed {
                h.tap("你好", awaitUpdate = false)
                h.hold("AS", "A", wait = false)
                h.hold("QW", "1", wait = false)
            }
            assertEquals("abcde你好A1f", h.edit.text.toString())
            assertEquals(3, h.input.dispatched)
            h.open(widthDp = 320, learn = learn)
            h.tap("⌫")
            h.hold("AS", "A")
            assertEquals("abcdAf", h.edit.text.toString())
            h.open(widthDp = 320, learn = learn)
            h.delayed {
                h.tap("⌫", awaitUpdate = false)
                h.hold("AS", "A", wait = false)
                h.hold("QW", "1", wait = false)
            }
            assertEquals("abcdA1f", h.edit.text.toString())
        }
    }

    @Test fun collapsedEditTextBackspaceKeepsBothQueuedChoices() = Harness().use { h ->
        h.start14()
        h.open(widthDp = 320)
        h.input.targetEditor = h.edit
        assertNull(h.input.getSelectedText(0))
        h.delayed {
            h.tap("⌫", awaitUpdate = false)
            h.hold("AS", "A", wait = false)
            h.hold("QW", "1", wait = false)
        }
        assertEquals("abcdA1f", h.edit.text.toString())
        assertEquals(2, h.input.dispatched)
    }

    @Test fun queuedChoicesWithUnreadableCursorContextKeepBothLetters() = Harness().use { h ->
        h.start14()
        h.open(widthDp = 320)
        h.input.targetEditor = h.edit
        h.input.unreadableCursorContext = true
        assertNull(h.input.getTextBeforeCursor(2, 0))
        assertNull(h.input.getTextAfterCursor(1, 0))
        h.delayed {
            h.tap("⌫", awaitUpdate = false)
            h.hold("AS", "A", wait = false)
            h.hold("QW", "1", wait = false)
        }
        assertEquals("abcdA1f", h.edit.text.toString())
        assertEquals(2, h.input.dispatched)
    }

    @Test fun externalSelectionRetiresHeldAndQueuedChoices() = Harness().use { h ->
        for (code in listOf("", "ni")) for (end in listOf(1, 4)) for (timing in 0..3) {
            h.start14()
            h.code(code)
            val box = h.beginHold("AS", "A")
            h.event(MotionEvent.ACTION_MOVE, box)
            h.delayed {
                if (timing >= 2) h.event(MotionEvent.ACTION_UP, box)
                h.edit.setSelection(1, end)
                if (timing % 2 == 0) h.service.onUpdateSelection(5, 5, 1, end, -1, -1)
                if (timing < 2) h.event(MotionEvent.ACTION_UP, box)
            }
            assertEquals("abcdef", h.edit.text.toString())
            assertEquals(0, h.input.dispatched)
            assertEquals(1, h.edit.selectionStart)
            assertEquals(end, h.edit.selectionEnd)
        }
        for (afterRelease in listOf(false, true)) {
            h.start14()
            h.code("ni")
            val candidate = h.rect("你")
            h.event(MotionEvent.ACTION_DOWN, candidate)
            h.delayed {
                if (afterRelease) h.event(MotionEvent.ACTION_UP, candidate)
                h.edit.setSelection(1, 4)
                if (!afterRelease) h.event(MotionEvent.ACTION_UP, candidate)
            }
            assertEquals(0, h.input.dispatched)
        }
        h.start14()
        h.hold("AS", "A")
        val digit = h.beginHold("QW", "1")
        h.selectionCallback(5, 6, -1, -1)
        h.event(MotionEvent.ACTION_MOVE, digit)
        h.event(MotionEvent.ACTION_UP, digit)
        h.drain()
        assertEquals("abcdeA1f", h.edit.text.toString())
    }

    @Test fun noticeConsumesWholeTouchAndPredictionCloseIsScoped() = Harness().use { h ->
        h.start14()
        h.open(widthDp = 280)
        h.code("n")
        h.hold("AS", "A")
        h.touch(MotionEvent.ACTION_DOWN, 165f, 24f)
        shadowOf(Looper.getMainLooper()).idleFor(2, TimeUnit.SECONDS)
        h.touch(MotionEvent.ACTION_UP, 165f, 24f)
        h.drain()
        h.unchanged("n")
        h.tap("你")
        assertEquals("abcde你f", h.edit.text.toString())
        h.tap("×")
        assertTrue(h.keys().none { h.label(it) == "×" })
        h.start14()
        h.code("ni")
        h.tap("你")
        h.delayed {
            h.code("h", false)
            h.tap("×", awaitUpdate = false)
        }
        assertEquals("h", h.state().composition.preedit)
        h.tap("清空")
        assertTrue(!h.state().composition.active)
    }

    @Test fun staleStripAndGridPreserveNewCodeAndRankedSpans() = Harness().use { h ->
        for (expanded in listOf(false, true)) {
            h.start14(ChineseInputMode.FourteenQuanpin)
            h.code("n")
            if (expanded) h.tap("∨")
            h.delayed {
                for (ch in "ibv") h.coordinator.accept(KeyboardAction.Pinyin(ch))
                h.tap("你", awaitUpdate = false)
            }
            h.unchanged("nibv")
            assertTrue(h.state().notice.contains("重新选词"))
        }
        for ((units, tail) in listOf(1 to "ibv", 2 to "bv")) {
            h.start14(ChineseInputMode.FourteenQuanpin)
            h.open(learn = false)
            h.code("nibv")
            val candidates = h.state().composition.candidates
            val index = candidates.indexOfFirst { it.text == "你" && it.consumedUnits == units }
            assertTrue(index > 0)
            val ranked = NeuralRerankerSession.applyScores(candidates, listOf(0, index), floatArrayOf(-100f, 100f))
            assertEquals("你", ranked.first().text)
            h.coordinator.accept(KeyboardAction.Select(0, ranked.first()))
            h.drain()
            assertEquals(tail, h.state().composition.preedit)
            assertEquals("abcde你f", h.edit.text.toString())
        }
    }

    @Test fun choicesFollowEveryPendingEdit() = Harness().use { h ->
        for ((code, action, result) in listOf(
            Triple("n", "年", "年A1"), Triple("nih", "⌫", "你A1"),
            Triple("n", "清空", "A1"), Triple("nih", "c", "你好A1"),
        )) {
            h.start14()
            h.code(code)
            h.delayed {
                if (action == "c") h.code(action, false) else h.tap(action, awaitUpdate = false)
                assertTrue(h.state().decoding)
                h.hold("AS", "A", wait = false)
                h.hold("QW", "1", wait = false)
            }
            println("ORDER $code $action -> ${h.edit.text}")
            assertEquals("abcde${result}f", h.edit.text.toString())
            assertTrue(!h.state().composition.active && !h.state().decoding)
        }
    }

    @Test fun mixedReadbackGatesLearningAndReportsRejection() = Harness().use { h ->
        h.start14()
        for (count in 0..3) {
            h.open(limit = 6 + count)
            val before = h.rows()
            h.code("nihc")
            h.hold("AS", "A")
            assertEquals(1, h.input.dispatched)
            assertEquals("abcde" + "你好A".take(count) + "f", h.edit.text.toString())
            assertEquals(count == 3, h.rows() != before)
            assertEquals(count < 3, h.state().notice.isNotEmpty())
        }
    }

    @Test fun revisionSessionAndPopup() = Harness().use { h ->
        h.start14()
        for (end in listOf("same", "different", "hidden", "cancel")) {
            h.tap("14小鹤 ▾")
            val menu = h.menu()
            assertEquals(16, menu.size)
            when (end) {
                "cancel" -> {
                    h.event(MotionEvent.ACTION_DOWN, h.bounds(menu.first()))
                    h.touch(MotionEvent.ACTION_CANCEL, 0f, 0f)
                }
                "hidden" -> { h.service.onWindowHidden(); h.start14() }
                else -> { h.service.onFinishInputView(true); h.open(widthDp = 320, learn = end == "same") }
            }
            assertTrue(h.menu().isEmpty())
            h.tap("BN")
            assertEquals("B", h.state().composition.preedit)
            h.tap("⌫")
            val target = h.beginHold("AS", "A")
            h.event(MotionEvent.ACTION_MOVE, target)
            when (end) {
                "cancel" -> h.touch(MotionEvent.ACTION_CANCEL, 0f, 0f)
                "hidden" -> h.service.onWindowHidden()
                else -> h.open(widthDp = 320, learn = end == "same")
            }
            h.event(MotionEvent.ACTION_UP, target)
            h.drain()
            assertEquals(0, h.input.dispatched)
            h.start14()
        }
        for (code in listOf("", "ni")) {
            h.code(code)
            for (key in listOf("AS", "QW")) {
                for (end in listOf(key, if (key == "AS") "DF" else "ER", "return", "outside")) {
                    val target = h.beginHold(key, if (key == "AS") "A" else "1")
                    assertTrue(target.top >= 0f)
                    assertTrue(ReflectionHelpers.getField<Any?>(h.press(), "selected") == null)
                    if (end == "return" || end == "outside") h.event(MotionEvent.ACTION_MOVE, target)
                    when (end) {
                        "outside" -> h.touch(MotionEvent.ACTION_UP, -20f, target.centerY())
                        "return" -> h.event(MotionEvent.ACTION_UP, h.rect(key))
                        else -> h.event(MotionEvent.ACTION_UP, h.rect(end))
                    }
                    h.drain()
                    assertEquals(code, h.state().composition.preedit)
                    assertEquals(0, h.input.dispatched)
                }
            }
        }
    }

    @Test fun revisionDelayedUtilityAndPredictions() = Harness().use { h ->
        h.start14()
        h.code("n", false)
        h.tap("，")
        h.unchanged("n")
        assertTrue(h.state().notice.contains("重按"))
        h.code("i", false)
        h.tap("清空")
        h.unchanged("ni")
        h.tap("⌫")
        val clear = h.rect("清空")
        h.event(MotionEvent.ACTION_DOWN, clear)
        h.coordinator.accept(KeyboardAction.Pinyin('i'))
        h.drain()
        h.event(MotionEvent.ACTION_UP, clear)
        h.drain()
        h.unchanged("ni")
        h.code("h", false)
        h.tap("清空")
        h.unchanged("nih")
        h.tap("清空")
        h.unchanged("")
        h.swipeUp("，")
        assertEquals("abcde。f", h.edit.text.toString())
        for (mixed in listOf(true, false)) {
            h.start14()
            h.code("ni")
            h.tap("你")
            val predicted = h.state().predictions.first()
            h.delayed {
                if (mixed) h.hold("AS", "A", wait = false) else h.code("h", false)
                h.tap(predicted, awaitUpdate = false)
                assertEquals("abcde你f", h.edit.text.toString())
            }
            assertEquals(if (mixed) "abcde你Af" else "abcde你f", h.edit.text.toString())
            assertTrue(h.state().predictions.isEmpty())
            if (!mixed) {
                assertEquals("h", h.state().composition.preedit)
                h.code("c")
                assertEquals("hc", h.state().composition.preedit)
            }
        }
    }

    @Test fun revisionMixedCoverage() = Harness().use { h ->
        for (input in listOf("n", "nih", "niha", "niau", "nibv", "u", "uv", "zhongg")) {
            h.start14(if (input == "n" || input == "nih") ChineseInputMode.FourteenXiaohe else ChineseInputMode.FourteenQuanpin)
            h.code(input)
            val comp = h.state().composition
            val top = comp.candidates.firstOrNull()
            println("PROTECTED $input ${top?.text} span=${top?.consumedUnits}")
            assertTrue(!comp.canMix(h.state().settings.chineseMode))
            if (input in listOf("niau", "nibv")) assertEquals(3, top?.consumedUnits)
            val box = h.beginHold("QW", "1")
            assertTrue(ReflectionHelpers.getField<Boolean>(h.press(), "blocked"))
            h.event(MotionEvent.ACTION_UP, box)
            h.drain()
            h.unchanged(input)
            if (input == "n") {
                h.code("i")
                h.tap("你")
                assertEquals("abcde你f", h.edit.text.toString())
            }
            if (input in listOf("niau", "nibv")) {
                h.tap(checkNotNull(top).text)
                assertEquals(input.takeLast(1), h.state().composition.preedit)
            }
        }
        h.start14(ChineseInputMode.Xiaohe)
        h.tap("n")
        h.hold("m", "？")
        h.hold("a", "@")
        h.swipeUp("q")
        h.unchanged("n")
        h.tap("i")
        h.hold("a", "@")
        h.hold("z", "*")
        assertEquals("abcde你@*f", h.edit.text.toString())
        h.start14(ChineseInputMode.T9Shuangpin)
        h.tapDigit(8)
        h.swipeUp("2 abc")
        h.unchanged("8")
        h.start14()
        h.code("ni")
        h.delayed { h.code("h", false); h.hold("AS", "A", wait = false) }
        h.unchanged("nih")
        assertTrue(h.state().notice.contains("A 未输入"))
        h.code("c")
        h.tap("∨")
        h.tap("你")
        assertEquals("hc", h.state().composition.preedit)
        h.tap("∧")
        h.hold("AS", "A")
        assertEquals("abcde你好Af", h.edit.text.toString())
        h.open(limit = 8, widthDp = 320)
        val rows = h.rows()
        h.code("nihc")
        h.hold("AS", "A")
        assertEquals("abcde你好f", h.edit.text.toString())
        assertEquals(1, h.input.dispatched)
        assertTrue(h.state().notice.contains("截断"))
        assertTrue(!h.state().composition.active)
        assertEquals(rows, h.rows())
    }

    @Test fun revisionFixedTargets() = Harness().use { h ->
        for (mode in listOf(ChineseInputMode.FourteenQuanpin, ChineseInputMode.FourteenXiaohe)) {
            h.start14(mode)
            val base = (mode.groups.toList() + listOf("，", "⌫")).associateWith { h.rect(it) }
            assertEquals(16, base.size)
            fun verify(stage: String) {
                for ((label, rect) in base) {
                    h.event(MotionEvent.ACTION_DOWN, rect)
                    val hit = ReflectionHelpers.getField<Any>(h.press(), "key")
                    assertEquals(rect, h.bounds(hit))
                    if (label == "，") assertTrue(ReflectionHelpers.getField<Any>(hit, "action") is KeyboardAction.Utility)
                    else assertEquals(label, h.label(hit))
                    println("HIT $mode $stage $label ${rect.centerX()},${rect.centerY()} -> ${h.label(hit)}")
                    h.touch(MotionEvent.ACTION_CANCEL, 0f, 0f)
                }
            }
            verify("idle")
            h.code("ni")
            verify("ni")
            h.tap("∨")
            h.tap("ni")
            assertEquals("ni", h.state().composition.locks[0])
            assertTrue(h.keys().any { h.label(it) == "∧" })
            h.tap("∧")
            verify("locked")
            h.tap("⌫")
            verify("deleted")
        }
    }

    @Test fun clearBeforeFirstRenderDropsPendingDigit() = Harness().use { keyboard ->
        keyboard.open()
        keyboard.tap("8 tuv", awaitUpdate = false)
        keyboard.tap("清空")
        assertTrue(!keyboard.state().composition.active)
        keyboard.tap("1")
        assertEquals("abcde，f", keyboard.edit.text.toString())
        assertTrue(keyboard.rows().isEmpty())
    }

    @Test fun stockEditorReceivesWholeAndSegmentedChineseFromServiceAndTouch() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            assertEquals("abcdef", h.edit.text.toString())
            h.tap("中国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())

            h.open()
            h.typePhrase()
            h.tap("中")
            assertEquals("abcde中f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())
            h.tap("国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(2, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t2"), h.rows())
        }
    }

    @Test fun expandedGridCommitsNativeCandidate() = Harness().use { h ->
        h.open()
        "4694".forEach { h.tapDigit(it.digitToInt()) }
        val meeting = h.state().composition.candidates.indexOfFirst { it.text == "会议" && it.consumedSyllables == 2 }
        assertTrue(meeting >= 0)
        h.tap("∨")
        h.tap("会议") { key ->
            val select = ReflectionHelpers.getField<KeyboardAction?>(key, "action") as? KeyboardAction.Select
            select?.index == meeting && ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll"
        }
        assertEquals("abcde会议f", h.edit.text.toString())
        h.typePhrase()
        h.tap("中国")
        assertEquals("abcde会议中国f", h.edit.text.toString())
    }

    @Test fun segmentedGridSelectionPreservesUnconsumedDigits() = Harness().use { h ->
        h.open(widthDp = 320)
        "8146".repeat(4).forEach { h.tapDigit(it.digitToInt()) }
        h.tap("∨")
        for (remaining in 3 downTo 0) {
            assertTrue(h.keys().any { h.label(it) == "∧" })
            h.tap("中国") { key ->
                val select = ReflectionHelpers.getField<KeyboardAction?>(key, "action") as? KeyboardAction.Select
                select?.candidate?.consumedSyllables == 2 && ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll"
            }
            assertEquals("abcde" + "中国".repeat(4 - remaining) + "f", h.edit.text.toString())
            assertEquals("8146".repeat(remaining), h.state().composition.digits.joinToString(""))
        }
        assertTrue(h.keys().none { h.label(it) == "∧" })
    }

    @Test fun sixModeSwitchAndSpaceConfirmWorkThroughProductionKeys() = Harness().use { h ->
        h.open()
        // 1. T9Shuangpin default: type 8146 + tap 空格 confirms "中国" (P0-1)
        h.typePhrase()
        assertEquals("abcdef", h.edit.text.toString())
        h.tap("空格")
        assertEquals("abcde中国f", h.edit.text.toString())
        assertEquals(listOf("中国\tzhong guo\t1"), h.rows())

        // 2. Select T9Quanpin ("九宫全拼 ▾"): type 94664486 -> "中国"
        h.chooseMode(ChineseInputMode.T9Quanpin)
        "94664486".forEach { h.tapDigit(it.digitToInt()) }
        h.tap("中国")
        assertEquals("abcde中国中国f", h.edit.text.toString())

        // 3. Select QwertyQuanpin ("26全拼 ▾"): type "zhongguo" -> "中国"
        h.chooseMode(ChineseInputMode.QwertyQuanpin)
        "zhongguo".forEach { h.tap(it.toString()) }
        h.tap("空格")
        assertEquals("abcde中国中国中国f", h.edit.text.toString())

        h.chooseMode(ChineseInputMode.Xiaohe)
        assertEquals(ChineseInputMode.Xiaohe, h.state().settings.chineseMode)
        assertTrue(h.state().settings.shuangpinHints)
        h.chooseMode(ChineseInputMode.FourteenQuanpin)
        assertEquals(ChineseInputMode.FourteenQuanpin, h.state().settings.chineseMode)
        h.chooseMode(ChineseInputMode.FourteenXiaohe)
        assertEquals(ChineseInputMode.FourteenXiaohe, h.state().settings.chineseMode)
        h.chooseMode(ChineseInputMode.T9Shuangpin)
        h.typePhrase()
        h.tap("中国")
        assertEquals("abcde中国中国中国中国f", h.edit.text.toString())
    }

    @Test fun utilityKeyFollowsCompositionAndSettings() = Harness().use { h ->
        h.open()
        for (mode in listOf(ChineseInputMode.FourteenXiaohe, ChineseInputMode.Xiaohe)) {
            h.chooseMode(mode)
            assertTrue(h.keys().none { h.label(it) == "助记" })
            val count = h.input.dispatched
            h.tap("，")
            assertEquals(count + 1, h.input.dispatched)
            assertTrue(h.edit.text.toString().endsWith("，f"))
            val first = if (mode.isFourteen) "BN" else "n"
            h.tap(first)
            h.tap("清空")
            assertTrue(!h.state().composition.active)
            h.tap(first)
            h.tap(if (mode.isFourteen) "UI" else "i")
            if (mode.isFourteen) {
                assertTrue(h.keys().none { h.label(it) == "分词" })
            } else {
                h.tap("分词")
                assertTrue(h.state().composition.preedit.endsWith("'"))
                h.tap("⌫")
                h.tap("⌫")
            }
            h.tap("清空")
            assertEquals(count + 1, h.input.dispatched)
        }
    }

    @Test fun mixedSelectionAndMenu() = Harness().use { h ->
        h.open(widthDp = 320, learn = false)
        for (mode in ChineseInputMode.entries) h.chooseMode(mode)
        h.chooseMode(ChineseInputMode.FourteenXiaohe)
        fun active(label: String): Set<String> = ReflectionHelpers.getField(
            h.keys().first { h.label(it) == label }, "activeFinals"
        )
        assertTrue(active("AS").isEmpty())
        h.tap("BN", swipe = -1)
        assertEquals(setOf("a"), active("AS"))
        assertEquals(setOf("an", "ing"), active("JK"))
        h.tap("⌫")
        h.tap("AS", swipe = -1)
        assertEquals(setOf("ai"), active("UI"))
        h.tap("⌫")
        h.hold("AS", "A", cancel = true)
        assertEquals("abcdef", h.edit.text.toString())
        h.tap("BN")
        assertEquals(setOf("a", "ong"), active("AS"))
        h.hold("AS", "A")
        assertEquals("B", h.state().composition.preedit)
        assertEquals("abcdef", h.edit.text.toString())
        h.tap("14小鹤 ▾")
        h.tap("14小鹤 ▾")
        assertEquals("B", h.state().composition.preedit)
        h.tap("⌫")
        h.tap("BN", swipe = 1)
        h.tap("UI", swipe = 1)
        h.tap("GH", swipe = 1)
        h.tap("CV", awaitUpdate = false, swipe = -1)
        h.hold("AS", "A")
        h.hold("QW", "1")
        assertEquals("abcde你好A1f", h.edit.text.toString())
        assertEquals(2, h.input.dispatched)
        listOf("UI", "UI", "JK", "OP").forEach { h.tap(it, awaitUpdate = false) }
        h.drain()
        h.tap("世界")
        assertEquals("abcde你好A1世界f", h.edit.text.toString())
        assertTrue(h.rows().isEmpty())
        h.tap("BN")
        h.chooseMode(ChineseInputMode.Microsoft)
        assertTrue(!h.state().composition.active)
        h.hold("q", "Q")
        h.chooseMode(ChineseInputMode.T9Shuangpin)
        h.hold("1", "0")
        h.hold("9 wxyz", "Z")
        assertEquals("abcde你好A1世界Q0Zf", h.edit.text.toString())
    }

    @Test fun fourteenTapSwipeLockAndLearningGate() = Harness().use { harness ->
        val context = RuntimeEnvironment.getApplication()
        val prefs = ImePreferences(context)
        prefs.setOneHanded(OneHandedMode.Right)
        for ((mode, code) in listOf(
            ChineseInputMode.FourteenQuanpin to "BUGAO", ChineseInputMode.FourteenXiaohe to "BUGC",
            ChineseInputMode.FourteenZiranma to "BUGJ", ChineseInputMode.FourteenMicrosoft to "MLTM",
            ChineseInputMode.FourteenSogou to "MLTM", ChineseInputMode.FourteenSmartABC to "MTTQ",
            ChineseInputMode.FourteenJiajia to "MQTJ",
        )) {
            prefs.setChineseMode(mode)
            harness.open(widthDp = 320, learn = false)
            assertEquals(mode, ImePreferences(context).settings().chineseMode)
            val labels = code.map { token -> mode.groups.first { it.first() == token } }
            val groups = harness.keys().filter { ReflectionHelpers.getField<String>(it, "control") == "group_letter" }
            assertEquals(14, groups.size)
            assertTrue(groups.none { ReflectionHelpers.getField<String>(it, "hint").contains('\n') })
            assertTrue(groups.all { key ->
                val hint = ReflectionHelpers.getField<String>(key, "hint")
                '/' !in hint && '零' !in hint && hint.split(' ').none { it.length == 1 }
            })
            if (mode.isShuangpin14) assertTrue(groups.any { ReflectionHelpers.getField<String>(it, "cornerHint") == "零" })
            harness.tap(labels.first())
            if (mode.isShuangpin14) {
                val next = harness.keys().first { harness.label(it) == labels[1] }
                assertEquals(false, ReflectionHelpers.getField<Boolean>(next, "accent"))
                val finals = ReflectionHelpers.getField<Set<String>>(next, "activeFinals")
                if (code.startsWith("M")) assertTrue("ing" in finals) else assertTrue("i" in finals)
                prefs.toggleShuangpinHints()
                harness.drain()
                assertEquals(false, harness.state().settings.shuangpinHints)
                prefs.toggleShuangpinHints()
                harness.drain()
            }
            labels.drop(1).forEach { harness.tap(it) }
            assertTrue(harness.keys().any { harness.label(it) == "清空" })
            assertTrue(harness.keys().none { harness.label(it) == "分词" })
            assertEquals(code, harness.state().composition.preedit)
            val first = harness.keys().first { ReflectionHelpers.getField<Any>(it, "gesture").toString() == "StripScroll" }
            assertEquals(harness.view.width * .18f, harness.bounds(first).left, .01f)
            harness.tap("∨")
            assertTrue(harness.keys().any { ReflectionHelpers.getField<KeyboardAction?>(it, "action") is KeyboardAction.Lock })
            harness.tap("∧")
            harness.tap("⌫")
            assertEquals(code.dropLast(1), harness.state().composition.preedit)
            harness.tap(labels.last())
            val word = if (code.startsWith("B")) "你好" else "明天"
            harness.tap(word)
            assertEquals("abcde${word}f", harness.edit.text.toString())
            assertTrue(harness.rows().isEmpty())
        }
        prefs.setChineseMode(ChineseInputMode.FourteenXiaohe)
        harness.open(learn = false)
        harness.tap("BN", swipe = 1)
        harness.tap("UI", swipe = 1)
        assertEquals("ni", harness.state().composition.preedit)
        harness.tap("∨")
        harness.tap("ni") { ReflectionHelpers.getField<KeyboardAction?>(it, "action") is KeyboardAction.Lock }
        assertEquals("ni", harness.state().composition.locks[0])
        harness.tap("∧")
        harness.tap("GH")
        harness.tap("CV", swipe = -1)
        assertEquals("niGc", harness.state().composition.preedit)
        harness.tap("∨")
        harness.tap("你好")
        assertEquals("abcde你好f", harness.edit.text.toString())
        prefs.setChineseMode(ChineseInputMode.FourteenMicrosoft)
        harness.open(learn = false)
        harness.tap("M")
        harness.tap("L;", swipe = 1)
        assertEquals("M;", harness.state().composition.preedit)
    }

    @Test fun confirmedWordCanResolveAnAmbiguousSyllable() = Harness().use { h ->
        ImePreferences(RuntimeEnvironment.getApplication()).setChineseMode(ChineseInputMode.Xiaohe)
        fun typeWord() {
            "lghg".forEach { h.tap(it.toString()) }
            h.tap("冷哼")
        }
        h.open(limit = 6)
        typeWord()
        assertEquals("abcdef", h.edit.text.toString())
        assertTrue(h.rows().isEmpty())
        h.open(learn = false)
        typeWord()
        assertEquals("abcde冷哼f", h.edit.text.toString())
        assertTrue(h.rows().isEmpty())
        h.open()
        typeWord()
        assertEquals("abcde冷哼f", h.edit.text.toString())
        assertEquals(listOf("冷哼\tleng heng\t1"), h.rows())
        h.coordinator.userDictionaryChanged()
        h.drain()
        assertTrue(h.state().predictions.isEmpty())
    }

    @Test fun explicitDoubleCodesConfirmOnlyResolvedReadings() = Harness().use { h ->
        ImePreferences(RuntimeEnvironment.getApplication()).setChineseMode(ChineseInputMode.Xiaohe)
        for (code in listOf("eg", "oc")) {
            h.open(widthDp = 320)
            code.forEach { h.tap(it.toString()) }
            h.tap("嗯")
            assertEquals("abcde嗯f", h.edit.text.toString())
            assertEquals(if (code == "eg") emptyList() else listOf("嗯\tng\t1"), h.rows())
        }
        h.open(widthDp = 320)
        "blmm".forEach { h.tap(it.toString()) }
        h.tap("∨")
        h.tap("𰻝")
        assertEquals("mm", h.state().composition.preedit)
        assertEquals("abcde𰻝f", h.edit.text.toString())
        assertTrue(h.keys().any { h.label(it) == "∧" })
        h.tap("面")
        assertEquals("abcde𰻝面f", h.edit.text.toString())
        assertTrue(h.keys().none { h.label(it) == "∧" })
        assertTrue(h.rows().contains("𰻝面\tbiang mian\t1"))
    }

    @Test fun qwertyShuangpinThroughServiceTouchEditorAndPrivateLearningGate() = Harness().use { harness ->
        val context = RuntimeEnvironment.getApplication()
        val prefs = ImePreferences(context)
        prefs.setOneHanded(OneHandedMode.Right)
        val cases = listOf(
            ChineseInputMode.Xiaohe to "mktm", ChineseInputMode.Ziranma to "mytm",
            ChineseInputMode.Microsoft to "m;tm", ChineseInputMode.Sogou to "m;tm",
            ChineseInputMode.SmartABC to "mytw", ChineseInputMode.Jiajia to "mqtj",
        )
        for ((mode, code) in cases) {
            prefs.setChineseMode(mode)
            harness.open(widthDp = 320, learn = false)
            assertEquals(mode, ImePreferences(context).settings().chineseMode)
            assertEquals(';' in code, harness.keys().any { harness.label(it) == ";" })
            harness.tap("m")
            val finalKey = harness.keys().first { harness.label(it) == code[1].toString() }
            assertEquals(false, ReflectionHelpers.getField<Boolean>(finalKey, "accent"))
            assertEquals(setOf("ing"), ReflectionHelpers.getField<Set<String>>(finalKey, "activeFinals"))
            prefs.toggleShuangpinHints()
            harness.drain()
            assertEquals(false, ImePreferences(context).settings().shuangpinHints)
            assertEquals("m", harness.state().composition.preedit)
            code.drop(1).forEach { harness.tap(it.toString()) }
            assertEquals(code, harness.state().composition.preedit)
            assertEquals("abcdef", harness.edit.text.toString())
            harness.tap("⌫")
            assertEquals(code.dropLast(1), harness.state().composition.preedit)
            prefs.toggleShuangpinHints()
            harness.drain()
            harness.tap(code.last().toString())
            harness.tap("明天")
            assertEquals("abcde明天f", harness.edit.text.toString())
            assertTrue(harness.rows().isEmpty())
        }
        prefs.setChineseMode(ChineseInputMode.Microsoft)
        harness.open()
        "vsgo".forEach { harness.tap(it.toString()) }
        harness.tap("中")
        assertEquals("go", harness.state().composition.preedit)
        harness.tap("国")
        assertEquals("abcde中国f", harness.edit.text.toString())
        assertEquals(listOf("中国\tzhong guo\t1"), harness.rows())
        prefs.setChineseMode(ChineseInputMode.QwertyQuanpin)
        harness.drain()
        assertTrue(harness.keys().none { harness.label(it) == ";" })
        harness.chooseMode(ChineseInputMode.Microsoft)
        assertEquals(ChineseInputMode.Microsoft, harness.state().settings.chineseMode)
        harness.tap("m")
        prefs.setChineseMode(ChineseInputMode.Sogou)
        harness.drain()
        assertTrue(!harness.state().composition.active)
        harness.tap("中 / 英")
        assertTrue(harness.keys().none { harness.label(it) == ";" || harness.label(it) == "助记" })
    }

    @Test fun expandedGridCommitsDeepCandidateFromTheProductionDictionary() = Harness().use { h ->
        h.open()
        h.chooseMode(ChineseInputMode.T9Quanpin)
        h.chooseMode(ChineseInputMode.QwertyQuanpin)
        "shi".forEach { h.tap(it.toString()) }
        val candidates = h.state().composition.candidates
        assertTrue("Expected a deep homophone list", candidates.size > 100)
        val index = candidates.lastIndex
        val candidate = candidates[index]
        h.tap("∨")
        h.tap(candidate.text) { key ->
            ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll" &&
                ReflectionHelpers.getField<KeyboardAction?>(key, "action") == KeyboardAction.Select(index, candidate, h.state().inputVersion)
        }
        assertEquals("abcde${candidate.text}f", h.edit.text.toString())
        assertEquals(1, h.input.dispatched)
        assertTrue(h.keys().none { h.label(it) == "∧" })
    }

    @Test fun truncationDoesNotLearnOrDispatchAgain() {
        Harness().use { h ->
            h.open(limit = 7)
            h.typePhrase()
            h.tap("中国")
            h.drain()
            h.drain()
            assertEquals("abcde中f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(emptyList<String>(), h.rows())
        }
    }

    @Test fun sameCaretExternalRewriteBlocksOldCandidateWithoutWrites() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.edit.setText("abcXYf")
            h.edit.setSelection(5)
            h.tap("中国")
            assertEquals("abcXYf", h.edit.text.toString())
            assertEquals(0, h.input.dispatched)
            assertEquals(emptyList<String>(), h.rows())
            assertTrue(h.keys().any { h.label(it) == "中国" })
        }
    }

    @Test fun staleComposingCallbackDoesNotBlockNextCandidate() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            assertTrue(h.input.setComposingRegion(6, 7))
            assertTrue(h.input.finishComposingText())
            h.typePhrase()
            h.tap("中国")
            assertEquals("abcde中国中国f", h.edit.text.toString())
            assertEquals(9, h.edit.selectionStart)

            // The editor had briefly reported an active span at caret 7. Its
            // callback reaches the IME after a confirmed commit moved to 9.
            h.selectionCallback(5, 7, 6, 7)
            h.selectionCallback(7, 9, -1, -1)
            h.typePhrase()
            h.tap("中国")
            assertEquals("API ${Build.VERSION.SDK_INT}", "abcde中国中国中国f" to 3,
                h.edit.text.toString() to h.input.dispatched)
            assertEquals(3, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t3"), h.rows())
        }
    }

    @Test fun sameCaretComposingStartAndEndControlLegacySubmission() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            assertTrue(h.input.setComposingRegion(1, 3))
            h.selectionCallback(5, 5, 1, 3)
            if (Build.VERSION.SDK_INT < 34) {
                h.tap("中国")
                assertEquals("abcdef", h.edit.text.toString())
                assertEquals(0, h.input.dispatched)
                assertEquals(emptyList<String>(), h.rows())
                assertTrue(h.keys().any { h.label(it) == "中国" })
            }
            assertTrue(h.input.finishComposingText())
            h.selectionCallback(5, 5, -1, -1)
            h.tap("中国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())
        }
    }

    @Test fun lateEndCannotClearNewSameCaretComposing() {
        for (acknowledged in listOf(false, true)) Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            if (acknowledged) h.selectionCallback(5, 7, -1, -1)
            val baseline = h.rows()
            h.typePhrase()
            assertTrue(h.input.setComposingRegion(6, 7))
            h.selectionCallback(7, 7, 6, 7)
            h.selectionCallback(5, 5, -1, -1)
            h.selectionCallback(5, 7, -1, -1)
            if (Build.VERSION.SDK_INT < 34) {
                h.tap("中国")
                assertEquals("abcde中国f", h.edit.text.toString())
                assertEquals(1, h.input.dispatched)
                assertEquals(baseline, h.rows())
            }
            assertTrue(h.input.finishComposingText())
            h.selectionCallback(7, 7, -1, -1)
            h.tap("中国")
            assertEquals("abcde中国中国f", h.edit.text.toString())
            assertEquals(2, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t${if (acknowledged) 4 else 2}"), h.rows())
        }
    }

    @Test fun externalSelectionReplacementAndCaretMoveWorkCleanly() {
        Harness().use { h ->
            h.open()
            // P0-3: Selecting text and committing a Chinese candidate replaces the selected range cleanly.
            h.edit.setSelection(3, 5)
            h.serviceSelection(5, 5, 3, 5, -1, -1)
            h.typePhrase()
            h.tap("中国")
            assertEquals("abc中国f", h.edit.text.toString())
            // Caret move during composition retires stale candidates cleanly.
            h.typePhrase()
            h.edit.setSelection(1)
            h.selectionCallback(5, 1, -1, -1)
            assertTrue(h.keys().none { h.label(it) == "中国" })
        }
    }

    @Test fun focusReplacementDiscardsOldComposingStateAndUsesNewEditor() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            val old = h.edit
            assertTrue(h.input.setComposingRegion(6, 7))
            h.selectionCallback(7, 7, 6, 7)
            h.open()
            h.typePhrase()
            h.tap("中国")
            assertEquals("abcde中国f", old.text.toString())
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t2"), h.rows())
        }
    }

    private class CountingConnection(target: InputConnection) : InputConnectionWrapper(target, false) {
        var dispatched = 0
        // The unattached Robolectric view has no window to deliver virtual keyboard events.
        var targetEditor: EditText? = null
        var contextReads = 0
        var missingContext = false
        var throwOnContext = false
        var unreadableCursorContext = false

        override fun sendKeyEvent(event: KeyEvent): Boolean {
            val editor = targetEditor ?: return super.sendKeyEvent(event)
            editor.dispatchKeyEvent(event)
            return true
        }

        override fun getTextAfterCursor(length: Int, flags: Int): CharSequence? =
            if (unreadableCursorContext) null else super.getTextAfterCursor(length, flags)

        override fun getSurroundingText(beforeLength: Int, afterLength: Int, flags: Int): android.view.inputmethod.SurroundingText? =
            if (unreadableCursorContext) null else super.getSurroundingText(beforeLength, afterLength, flags)

        override fun getTextBeforeCursor(length: Int, flags: Int): CharSequence? {
            contextReads++
            check(!throwOnContext)
            return if (missingContext || unreadableCursorContext) null else super.getTextBeforeCursor(length, flags)
        }

        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            dispatched++
            return super.commitText(text, newCursorPosition)
        }

        override fun replaceText(start: Int, end: Int, text: CharSequence, newCursorPosition: Int, textAttribute: TextAttribute?): Boolean {
            dispatched++
            return super.replaceText(start, end, text, newCursorPosition, textAttribute)
        }
    }

    private class Harness : AutoCloseable {
        private val app = RuntimeEnvironment.getApplication()
        private val controller = Robolectric.buildService(MigalaInputMethodService::class.java).create()
        val service = controller.get()
        val coordinator = ReflectionHelpers.getField<InputSessionCoordinator>(service, "coordinator")
        private val worker = ReflectionHelpers.getField<ExecutorService>(coordinator, "worker")
        val view = service.onCreateInputView() as KeyboardHost
        lateinit var edit: EditText
        lateinit var input: CountingConnection

        fun open(limit: Int? = null, widthDp: Int = 400, learn: Boolean = true, password: Boolean = false) {
            val info = EditorInfo()
            edit = EditText(app).apply {
                inputType = InputType.TYPE_CLASS_TEXT
                setText("abcdef")
                setSelection(5)
                if (limit != null) filters = arrayOf(InputFilter.LengthFilter(limit))
            }
            val real = checkNotNull(edit.onCreateInputConnection(info))
            if (password) info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            assertTrue(info.extras == null || info.extras.isEmpty)
            if (!learn) info.imeOptions = info.imeOptions or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
            info.initialSelStart = 5
            info.initialSelEnd = 5
            input = CountingConnection(real)
            ReflectionHelpers.setField(service, "mStartedInputConnection", input)
            service.onStartInput(info, false)
            service.onStartInputView(info, false)
            val width = (widthDp * app.resources.displayMetrics.density).toInt()
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
            view.layout(0, 0, width, view.measuredHeight)
            drain()
        }

        fun typePhrase() {
            for (label in listOf("8 tuv", "1", "4 ghi", "6 mno")) tap(label)
        }

        fun tapDigit(digit: Int) {
            val labels = listOf("", "1", "2 abc", "3 def", "4 ghi", "5 jkl", "6 mno", "7 pqrs", "8 tuv", "9 wxyz")
            tap(labels[digit])
        }

        fun selectionCallback(old: Int, next: Int, cStart: Int, cEnd: Int) {
            serviceSelection(old, old, next, next, cStart, cEnd)
        }

        fun serviceSelection(oldStart: Int, oldEnd: Int, start: Int, end: Int, cStart: Int, cEnd: Int) {
            service.onUpdateSelection(oldStart, oldEnd, start, end, cStart, cEnd)
            drain()
        }

        fun keys(): List<Any> = ReflectionHelpers.getField(view.getChildAt(0), "keys")
        fun label(key: Any): String = ReflectionHelpers.getField(key, "label")

        fun state(): KeyboardUiState = ReflectionHelpers.getField(coordinator, "state")

        fun chooseMode(mode: ChineseInputMode) {
            tap("${state().settings.chineseMode.shortLabel} ▾")
            val menu = ReflectionHelpers.getField<List<Any>>(view.getChildAt(0), "modeMenu")
            assertEquals(16, menu.size)
            assertEquals(1, menu.count { ReflectionHelpers.getField<Boolean>(it, "accent") })
            val item = menu.single { ReflectionHelpers.getField<KeyboardAction>(it, "action") == KeyboardAction.SetMode(mode) }
            val rect = ReflectionHelpers.getField<RectF>(item, "bounds")
            touch(MotionEvent.ACTION_DOWN, rect.centerX(), rect.centerY())
            touch(MotionEvent.ACTION_UP, rect.centerX(), rect.centerY())
            drain()
            assertEquals(mode, state().settings.chineseMode)
        }

        fun start14(mode: ChineseInputMode = ChineseInputMode.FourteenXiaohe) {
            val prefs = ImePreferences(app)
            prefs.setChineseMode(mode)
            prefs.setOneHanded(OneHandedMode.Right)
            open(widthDp = 320)
        }

        fun code(input: String, wait: Boolean = true) {
            for (ch in input) {
                val group = state().settings.chineseMode.groups.first { ch.uppercaseChar() in it }
                val swipe = if (group.length == 1) 0 else if (group.first() == ch.uppercaseChar()) -1 else 1
                tap(group, awaitUpdate = wait, swipe = swipe)
            }
        }

        fun unchanged(code: String) {
            assertEquals(code, state().composition.preedit)
            assertEquals("abcdef", edit.text.toString())
            assertEquals(0, input.dispatched)
        }

        fun delayed(block: () -> Unit) {
            val gate = java.util.concurrent.CountDownLatch(1)
            worker.execute { gate.await(10, TimeUnit.SECONDS) }
            try { block() } finally { gate.countDown() }
            repeat(3) { drain() }
        }

        fun menu(): List<Any> = ReflectionHelpers.getField(view.getChildAt(0), "modeMenu")
        fun press(): Any = ReflectionHelpers.getField(view.getChildAt(0), "press")
        fun bounds(key: Any): RectF = ReflectionHelpers.getField(key, "bounds")
        fun rect(name: String) = bounds(keys().first { label(it) == name })
        fun event(action: Int, rect: RectF) = touch(action, rect.centerX(), rect.centerY())

        fun swipeUp(name: String) {
            val key = RectF(rect(name))
            event(MotionEvent.ACTION_DOWN, key)
            key.offset(0f, -30 * app.resources.displayMetrics.density)
            event(MotionEvent.ACTION_MOVE, key)
            event(MotionEvent.ACTION_UP, key)
            drain()
        }

        fun beginHold(label: String, value: String): RectF {
            val child = view.getChildAt(0)
            val rect = ReflectionHelpers.getField<RectF>(keys().first { label(it) == label }, "bounds")
            touch(MotionEvent.ACTION_DOWN, rect.centerX(), rect.centerY())
            val active = ReflectionHelpers.getField<Any>(child, "press")
            // Detached Robolectric hosts lack a ViewRoot to run View.postDelayed.
            ReflectionHelpers.getField<Runnable>(child, "secondaryHold").run()
            val choices = ReflectionHelpers.getField<List<Any>>(active, "choices")
            return bounds(choices.single { label(it) == value })
        }

        fun hold(label: String, value: String, cancel: Boolean = false, wait: Boolean = true) {
            val box = beginHold(label, value)
            val x = if (cancel) -20f else box.centerX()
            touch(MotionEvent.ACTION_MOVE, x, box.centerY())
            touch(MotionEvent.ACTION_UP, x, box.centerY())
            if (wait) drain()
        }

        fun touch(action: Int, x: Float, y: Float) {
            val now = SystemClock.uptimeMillis()
            val event = MotionEvent.obtain(now, now, action, x, y, 0)
            try { assertTrue(view.getChildAt(0).dispatchTouchEvent(event)) } finally { event.recycle() }
        }

        fun tap(label: String, awaitUpdate: Boolean = true, swipe: Int = 0, matches: (Any) -> Boolean = { true }) {
            val child = view.getChildAt(0)
            fun visibleKey() = keys().firstOrNull { key ->
                if (label(key) != label || !matches(key)) return@firstOrNull false
                val bounds: RectF = ReflectionHelpers.getField(key, "bounds")
                val clip: RectF? = ReflectionHelpers.getField(key, "clip")
                clip == null || clip.contains(bounds.centerX(), bounds.centerY())
            }
            var key = visibleKey()
            if (key == null && label != "∨") {
                if (keys().any { label(it) == "∨" }) tap("∨")
                key = visibleKey()
                repeat(24) {
                    if (key != null) return@repeat
                    val grid = keys().firstOrNull { entry ->
                        ReflectionHelpers.getField<Any>(entry, "gesture").toString() == "GridScroll"
                    } ?: return@repeat
                    val clip: RectF = ReflectionHelpers.getField(grid, "clip")
                        ?: ReflectionHelpers.getField(grid, "bounds")
                    val at = SystemClock.uptimeMillis()
                    for ((action, y) in listOf(MotionEvent.ACTION_DOWN to (clip.bottom - 20),
                        MotionEvent.ACTION_MOVE to (clip.top + 12), MotionEvent.ACTION_UP to (clip.top + 12))) {
                        val event = MotionEvent.obtain(at, SystemClock.uptimeMillis(), action, clip.centerX(), y, 0)
                        try { child.dispatchTouchEvent(event) } finally { event.recycle() }
                    }
                    key = visibleKey()
                }
            }
            val bounds: RectF = ReflectionHelpers.getField(checkNotNull(key) { "Missing $label" }, "bounds")
            val time = SystemClock.uptimeMillis()
            for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                val offset = if (action == MotionEvent.ACTION_UP) swipe * 24f * child.resources.displayMetrics.density else 0f
                val event = MotionEvent.obtain(time, time, action, bounds.centerX() + offset, bounds.centerY(), 0)
                try { assertTrue(child.dispatchTouchEvent(event)) } finally { event.recycle() }
            }
            if (awaitUpdate) drain()
        }

        fun drain() {
            repeat(3) {
                worker.submit {}.get(5, TimeUnit.SECONDS)
                shadowOf(Looper.getMainLooper()).idle()
                if (view.isLayoutRequested) {
                    view.measure(View.MeasureSpec.makeMeasureSpec(view.width, View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
                    view.layout(0, 0, view.width, view.measuredHeight)
                }
            }
        }

        fun rows(): List<String> {
            val dictionary = app.filesDir.resolve("sys_dict.bin").absolutePath
            val database = app.filesDir.resolve("user_dict.sqlite3").absolutePath
            return MigalaNative.open(dictionary, database).use { observer ->
                observer.exportTsv().lineSequence().filter { it.isNotBlank() && !it.startsWith('#') }
                    .map { it.split('\t').take(3).joinToString("\t") }.toList()
            }
        }

        override fun close() { controller.destroy() }
    }
}
