package org.zacard.migalaime.app

import android.graphics.RectF
import android.os.Build
import android.os.Looper
import android.os.SystemClock
import android.text.InputFilter
import android.text.InputType
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.TextAttribute
import android.widget.EditText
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

    @Test fun firstStrokeFilterCommitsNativeCandidateAndLeavesNextWordUnfiltered() = Harness().use { h ->
        h.open()
        "4694".forEach { h.tapDigit(it.digitToInt()) }
        val meeting = h.state().composition.candidates.indexOfFirst { it.text == "会议" && it.consumedSyllables == 2 }
        assertTrue(meeting >= 0)
        h.tap("∨")
        h.tap("丿")
        assertTrue(h.keys().none { h.label(it) == "回忆" })
        assertTrue(h.keys().any { h.label(it).startsWith("第2字") })
        assertEquals("会议", h.keys().first { key ->
            ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll" &&
                ReflectionHelpers.getField<KeyboardAction?>(key, "action") is KeyboardAction.Select
        }.let(h::label))
        h.tap("丶")
        assertTrue(h.keys().none { h.label(it) == "柜子" || h.label(it) == "回忆" })
        h.tap("会议") { key ->
            val select = ReflectionHelpers.getField<KeyboardAction?>(key, "action") as? KeyboardAction.Select
            select?.index == meeting && ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll"
        }
        assertEquals("abcde会议f", h.edit.text.toString())
        h.typePhrase()
        assertTrue(h.keys().none { ReflectionHelpers.getField<String>(it, "control").startsWith("stroke") })
        h.tap("中国")
        assertEquals("abcde会议中国f", h.edit.text.toString())
    }

    @Test fun firstStrokesMatchTheTextOfDifferentDictionaryReadings() = Harness().use { h ->
        h.open()
        "8638".forEach { h.tapDigit(it.digitToInt()) }
        val candidates = h.state().composition.candidates
        val rawIndex = candidates.indexOfFirst { it.text == "说服" && it.pinyin == "shui fu" }
        assertTrue(rawIndex >= 0)
        h.tap("∨")
        h.tap("丶")
        h.tap("丿")
        h.tap("说服") { key ->
            val select = ReflectionHelpers.getField<KeyboardAction?>(key, "action") as? KeyboardAction.Select
            select == KeyboardAction.Select(rawIndex, candidates[rawIndex]) &&
                ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll"
        }
        assertEquals("abcde说服f", h.edit.text.toString())
    }

    @Test fun expandingBeforeTheLastDigitUpdatesKeepsTheStrokePickerOpen() = Harness().use { h ->
        h.open(widthDp = 320)
        "8146814681".forEach { h.tapDigit(it.digitToInt()) }
        assertEquals(5, h.state().composition.syllableCount)
        h.tap("4 ghi", awaitUpdate = false)
        h.tap("6 mno", awaitUpdate = false)
        h.tap("∨", awaitUpdate = false)
        h.tap("丨", awaitUpdate = false)
        h.drain()

        assertEquals(6, h.state().composition.syllableCount)
        assertTrue(h.keys().any { h.label(it) == "∧" })
        assertTrue(h.keys().any { h.label(it).startsWith("第2字") })
        assertEquals(listOf("㇐", "丨", "丿", "丶", "𠃍"), h.strokeLabels())
    }

    @Test fun strokePickerReachesEveryCompleteSlotAndResetsAfterSelection() {
        val labels = listOf("㇐", "丨", "丿", "丶", "𠃍")
        for ((code, word, strokes) in listOf(
            Triple("8146469458", "中国回忆录", listOf(2, 2, 2, 4, 5)),
            Triple("814646945891", "中国回忆具有", listOf(2, 2, 2, 4, 2, 1)),
            Triple("81464694589129", "中国回忆录右边", listOf(2, 2, 2, 4, 5, 1, 5)),
            Triple("8146".repeat(15) + "4694", "中国".repeat(15) + "回忆", List(31) { 2 } + 4),
        )) Harness().use { h ->
            h.open(widthDp = 320, learn = false)
            val length = word.length
            code.dropLast(1).forEach { h.tapDigit(it.digitToInt()) }
            h.tap("∨")
            assertTrue(h.strokeLabels().isEmpty())
            h.tap("∧")
            h.tapDigit(code.last().digitToInt())
            if (length == 32) h.tapDigit(8)
            val composition = h.state().composition
            assertEquals(code, composition.digits.joinToString(""))
            assertEquals(length, composition.syllableCount)
            val target = checkNotNull(composition.candidates.withIndex().firstOrNull { (_, item) ->
                item.consumedSyllables == length && item.text == word
            }) { "Missing $word for $code, got ${composition.candidates.take(8).map { it.text }}" }
            h.tap("∨")
            assertTrue(h.keys().any { h.label(it).endsWith("第1字") })
            for ((slot, stroke) in strokes.withIndex()) {
                assertEquals(labels, h.strokeLabels())
                val mask = MigalaNative.candidateFirstStrokes(target.value.text, slot)
                assertTrue(mask and (1 shl (stroke - 1)) != 0)
                h.tap(labels[stroke - 1])
                if (slot + 1 < length) assertTrue(h.keys().any { h.label(it).startsWith("第${slot + 2}字") })
            }
            assertTrue(h.strokeLabels().isEmpty())
            h.tap(target.value.text) { key ->
                ReflectionHelpers.getField<KeyboardAction?>(key, "action") == KeyboardAction.Select(target.index, target.value)
            }
            assertEquals("abcde${target.value.text}f", h.edit.text.toString())
            assertTrue(h.state().composition.digits.isEmpty())
            assertTrue(h.strokeLabels().isEmpty())
            h.typePhrase()
            h.tap("∨")
            assertTrue(h.keys().any { h.label(it).endsWith("第1字") })
        }
    }

    @Test fun segmentedSelectionRestartsStrokeSlotsOnTheUnconsumedDigits() = Harness().use { h ->
        h.open(widthDp = 320)
        "8146".repeat(4).forEach { h.tapDigit(it.digitToInt()) }
        val segment = h.state().composition.candidates.withIndex().first { it.value.text == "中国" && it.value.consumedSyllables == 2 }
        h.tap("∨")
        h.tap("丿")
        h.tap(segment.value.text) { key ->
            ReflectionHelpers.getField<KeyboardAction?>(key, "action") == KeyboardAction.Select(segment.index, segment.value)
        }
        assertEquals("abcde中国f", h.edit.text.toString())
        assertEquals("8146".repeat(3), h.state().composition.digits.joinToString(""))
        assertTrue(h.strokeLabels().isEmpty())
        h.tap("∨")
        assertTrue(h.keys().any { h.label(it).endsWith("第1字") })
    }

    @Test fun sixModeSwitchAndSpaceConfirmWorkThroughProductionKeys() = Harness().use { h ->
        h.open()
        // 1. T9Shuangpin default: type 8146 + tap 空格 confirms "中国" (P0-1)
        h.typePhrase()
        assertEquals("abcdef", h.edit.text.toString())
        h.tap("空格")
        assertEquals("abcde中国f", h.edit.text.toString())
        assertEquals(listOf("中国\tzhong guo\t1"), h.rows())

        // 2. Cycle to T9Quanpin ("九宫全拼 ▾"): type 94664486 -> "中国"
        h.tap("天枢双拼 ▾")
        "94664486".forEach { h.tapDigit(it.digitToInt()) }
        h.tap("中国")
        assertEquals("abcde中国中国f", h.edit.text.toString())

        // 3. Cycle to QwertyQuanpin ("26全拼 ▾"): type "zhongguo" -> "中国"
        h.tap("九宫全拼 ▾")
        "zhongguo".forEach { h.tap(it.toString()) }
        h.tap("空格")
        assertEquals("abcde中国中国中国f", h.edit.text.toString())

        h.tap("26全拼 ▾")
        assertEquals(ChineseInputMode.Xiaohe, h.state().settings.chineseMode)
        assertTrue(h.state().settings.shuangpinHints)
        h.tap("小鹤 ▾")
        assertEquals(ChineseInputMode.FourteenQuanpin, h.state().settings.chineseMode)
        h.tap("14全拼 ▾")
        assertEquals(ChineseInputMode.FourteenXiaohe, h.state().settings.chineseMode)
        h.tap("14小鹤 ▾")
        h.typePhrase()
        h.tap("中国")
        assertEquals("abcde中国中国中国中国f", h.edit.text.toString())
    }

    @Test fun fourteenTapSwipeLockStrokeAndLearningGate() = Harness().use { harness ->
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
                assertTrue(ReflectionHelpers.getField(next, "accent"))
                harness.tap("助记")
                assertEquals(false, harness.state().settings.shuangpinHints)
                harness.tap("助记")
            }
            labels.drop(1).forEach { harness.tap(it) }
            assertEquals(code, harness.state().composition.preedit)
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
        harness.tap("ni") { ReflectionHelpers.getField<KeyboardAction?>(it, "action") is KeyboardAction.Lock }
        assertEquals("ni", harness.state().composition.locks[0])
        harness.tap("GH")
        harness.tap("CV", swipe = -1)
        assertEquals("niGc", harness.state().composition.preedit)
        harness.tap("∨")
        assertEquals(5, harness.strokeLabels().size)
        harness.tap("丿")
        harness.tap("你好")
        assertEquals("abcde你好f", harness.edit.text.toString())
        prefs.setChineseMode(ChineseInputMode.FourteenMicrosoft)
        harness.open(learn = false)
        harness.tap("M")
        harness.tap("L;", swipe = 1)
        assertEquals("M;", harness.state().composition.preedit)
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
            assertTrue(ReflectionHelpers.getField(finalKey, "accent"))
            assertEquals("ing", ReflectionHelpers.getField<String>(finalKey, "hint"))
            harness.tap("助记")
            assertEquals(false, ImePreferences(context).settings().shuangpinHints)
            assertEquals("m", harness.state().composition.preedit)
            code.drop(1).forEach { harness.tap(it.toString()) }
            assertEquals(code, harness.state().composition.preedit)
            assertEquals("abcdef", harness.edit.text.toString())
            harness.tap("⌫")
            assertEquals(code.dropLast(1), harness.state().composition.preedit)
            harness.tap("助记")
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
        harness.tap("26全拼 ▾")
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
        h.tap("天枢双拼 ▾")
        h.tap("九宫全拼 ▾")
        "shi".forEach { h.tap(it.toString()) }
        val candidates = h.state().composition.candidates
        assertTrue("Expected a deep homophone list", candidates.size > 100)
        val index = candidates.lastIndex
        val candidate = candidates[index]
        h.tap("∨")
        h.tap(candidate.text) { key ->
            ReflectionHelpers.getField<Any>(key, "gesture").toString() == "GridScroll" &&
                ReflectionHelpers.getField<KeyboardAction?>(key, "action") == KeyboardAction.Select(index, candidate)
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
        private val service = controller.get()
        private val coordinator = ReflectionHelpers.getField<InputSessionCoordinator>(service, "coordinator")
        private val worker = ReflectionHelpers.getField<ExecutorService>(coordinator, "worker")
        private val view = service.onCreateInputView() as KeyboardHost
        lateinit var edit: EditText
        lateinit var input: CountingConnection

        fun open(limit: Int? = null, widthDp: Int = 400, learn: Boolean = true) {
            val info = EditorInfo()
            edit = EditText(app).apply {
                inputType = InputType.TYPE_CLASS_TEXT
                setText("abcdef")
                setSelection(5)
                if (limit != null) filters = arrayOf(InputFilter.LengthFilter(limit))
            }
            val real = checkNotNull(edit.onCreateInputConnection(info))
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
        fun strokeLabels(): List<String> = keys().filter {
            ReflectionHelpers.getField<String>(it, "control").startsWith("stroke:")
        }.map(::label)

        fun state(): KeyboardUiState = ReflectionHelpers.getField(coordinator, "state")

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
