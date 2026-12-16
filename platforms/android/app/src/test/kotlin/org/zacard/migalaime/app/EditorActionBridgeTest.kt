package org.zacard.migalaime.app

import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedText
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.SurroundingText
import android.view.inputmethod.TextAttribute
import android.view.inputmethod.TextSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.Panels

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class EditorActionBridgeTest {
    @Test fun passwordVariationsRouteToPrivateEnglishOrNumeric() {
        for (variation in listOf(InputType.TYPE_TEXT_VARIATION_PASSWORD, InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD, InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD)) {
            val route = route(InputType.TYPE_CLASS_TEXT or variation)
            assertEquals(Panels.English, route.panel)
            assertTrue(route.privateInput)
            assertFalse(route.allowChinese)
        }
        val pin = route(InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD)
        assertEquals(Panels.Number, pin.panel)
        assertTrue(pin.privateInput)
    }

    @Test fun numericPhoneAndAddressVariationsRouteToDirectInput() {
        for (type in listOf(InputType.TYPE_CLASS_PHONE, InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL)) {
            assertEquals(Panels.Number, route(type).panel)
            assertFalse(route(type).allowChinese)
        }
        for (type in listOf(InputType.TYPE_TEXT_VARIATION_URI, InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS, InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS)) {
            assertEquals(Panels.English, route(InputType.TYPE_CLASS_TEXT or type).panel)
        }
        // P0-2: IME_FLAG_NO_PERSONALIZED_LEARNING allows Chinese input while disabling learning.
        val incognito = route(InputType.TYPE_CLASS_TEXT, EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING)
        assertEquals(Panels.Chinese, incognito.panel)
        assertTrue(incognito.allowChinese)
        assertFalse(incognito.privateInput)
        assertFalse(incognito.allowLearning)
    }

    @Test fun enterLabelsAndActionFollowEditorInfo() {
        val labels = mapOf(
            EditorInfo.IME_ACTION_SEARCH to "搜索",
            EditorInfo.IME_ACTION_SEND to "发送",
            EditorInfo.IME_ACTION_GO to "前往",
            EditorInfo.IME_ACTION_NEXT to "下一项",
            EditorInfo.IME_ACTION_DONE to "完成",
            EditorInfo.IME_ACTION_PREVIOUS to "上一项",
            EditorInfo.IME_ACTION_NONE to "换行",
            EditorInfo.IME_ACTION_UNSPECIFIED to "换行",
        )
        for ((action, label) in labels) assertEquals(label, route(InputType.TYPE_CLASS_TEXT, action).enterLabel)
        val customInfo = EditorInfo().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            imeOptions = EditorInfo.IME_ACTION_UNSPECIFIED
            actionLabel = "发送"
            actionId = 77
        }
        val customRoute = EditorRoute.from(customInfo)
        assertEquals("发送", customRoute.enterLabel)
        val input = RecordingInput()
        EditorActionBridge({ input }, customRoute).enter()
        assertEquals(listOf(77), input.actions)
        input.actions.clear()
        EditorActionBridge({ input }, route(InputType.TYPE_CLASS_TEXT, EditorInfo.IME_ACTION_SEARCH)).enter()
        assertEquals(listOf(EditorInfo.IME_ACTION_SEARCH), input.actions)
        val multiLineNoEnter = EditorRoute.from(EditorInfo().apply {
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_ENTER_ACTION
            actionLabel = "发送"
            actionId = 77
        })
        assertEquals("换行", multiLineNoEnter.enterLabel)
        EditorActionBridge({ input }, multiLineNoEnter).enter()
        assertEquals("\n", input.value)
    }

    @Test @Config(sdk = [30, 34])
    fun refusedOrUnconfirmedEnglishCompletionRetainsPrefix() {
        for (word in listOf("hello", "heal")) for (failure in listOf("reject", "ignore", "throw", "unreadable")) {
            val input = RecordingInput("x hel!", 5).apply {
                acceptCommit = failure != "reject"
                ignoreCommit = failure == "ignore"
                throwOnCommit = failure == "throw"
                rejectReads = failure == "unreadable"
            }
            val result = bridge(input).replaceEnglishPrefix("hel", word)
            assertEquals("$word $failure", "x hel!", input.value)
            assertFalse(result == EditorActionBridge.CommitResult.Confirmed)
            assertTrue(input.unitDeletes.isEmpty())
        }
    }

    @Test fun editorFailureLogIsBoundedAndExcludesInputAndExceptionMessages() {
        val input = RecordingInput("敏感内容", 4)
        val wrapper = object : InputConnectionWrapper(input, false) {
            override fun getSelectedText(flags: Int): CharSequence = error("敏感内容和异常详情")
            override fun sendKeyEvent(event: KeyEvent) = true
        }
        val bridge = EditorActionBridge({ wrapper }, route(InputType.TYPE_CLASS_TEXT), 4, 4)
        repeat(150) { bridge.backspace() }
        val records = LocalEventLog.snapshot()
        assertEquals(128, records.size)
        assertTrue(records.all { it == "Backspace:State" })
        assertEquals("敏感内容", input.value)
    }

    @Test @Config(sdk = [30, 34])
    fun englishCorrectionLeavesCaretAfterRejectedPrefixAndSupportsRetry() {
        val input = RecordingInput("Say teh!", 7)
        val bridge = bridge(input)
        input.acceptCommit = false
        assertEquals(EditorActionBridge.CommitResult.Blocked, bridge.replaceEnglishPrefix("teh", "the"))
        assertEquals("Say teh!", input.value)
        assertEquals(7, input.start)
        assertEquals(7, input.end)
        input.acceptCommit = true
        assertEquals(EditorActionBridge.CommitResult.Confirmed, bridge.replaceEnglishPrefix("teh", "the"))
        assertEquals("Say the!", input.value)
    }

    @Test fun backspaceReadFailureDelegatesOneDeleteKey() {
        for (read in listOf("selection", "before", "after")) assertDelegatedBackspace(read, throws = true)
    }

    @Test fun nullBeforeCursorDelegatesEachRepeatedBackspace() = assertDelegatedBackspace("before", repeats = 12)
    @Test fun nullAfterCursorDelegatesBackspace() = assertDelegatedBackspace("after")
    @Test fun nullSelectedTextAtCollapsedCaretDeletesOneCodePoint() {
        val input = RecordingInput("a😀b", 3)
        val wrapper = object : InputConnectionWrapper(input, false) {
            override fun getSelectedText(flags: Int): CharSequence? = null
            override fun sendKeyEvent(event: KeyEvent): Boolean = error("unexpected key event")
        }
        EditorActionBridge({ wrapper }, route(InputType.TYPE_CLASS_TEXT), 3, 3).backspace()
        assertEquals(1, input.codePointDeletes)
        assertTrue(input.unitDeletes.isEmpty())
        assertEquals("ab", input.value)
    }

    @Test fun nullSelectedTextWithKnownRangeDelegatesBackspace() =
        assertDelegatedBackspace("selection", start = 1)

    private fun assertDelegatedBackspace(failure: String, throws: Boolean = false, repeats: Int = 1, start: Int = 3) {
        val input = RecordingInput("a😀b", start, 3)
        val events = mutableListOf<Pair<Int, Int>>()
        val wrapper = object : InputConnectionWrapper(input, false) {
            fun read(name: String, value: CharSequence): CharSequence? {
                if (name != failure) return value
                check(!throws)
                return null
            }
            override fun getSelectedText(flags: Int) = read("selection", input.getSelectedText(flags))
            override fun getTextBeforeCursor(n: Int, flags: Int) = read("before", input.getTextBeforeCursor(n, flags))
            override fun getTextAfterCursor(n: Int, flags: Int) = read("after", input.getTextAfterCursor(n, flags))
            override fun sendKeyEvent(event: KeyEvent): Boolean {
                events += event.action to event.keyCode
                return input.sendKeyEvent(event)
            }
        }
        val bridge = EditorActionBridge({ wrapper }, route(InputType.TYPE_CLASS_TEXT), start, 3)
        repeat(repeats) {
            events.clear()
            bridge.backspace()
            assertTrue(input.unitDeletes.isEmpty())
            assertEquals(0, input.codePointDeletes)
            assertEquals(listOf(KeyEvent.ACTION_DOWN to KeyEvent.KEYCODE_DEL, KeyEvent.ACTION_UP to KeyEvent.KEYCODE_DEL), events)
            if (it == 0) assertEquals("ab", input.value)
        }
    }

    @Test fun backspaceFailureCannotFollowChangedSelectionOrEditor() {
        for (detach in listOf(false, true)) {
            val input = RecordingInput("ab", 2)
            lateinit var bridge: EditorActionBridge
            val wrapper = object : InputConnectionWrapper(input, false) {
                override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence? {
                    if (detach) bridge.detach() else bridge.updateSelection(1, 1)
                    return null
                }
                override fun sendKeyEvent(event: KeyEvent): Boolean = error("stale deletion")
            }
            bridge = EditorActionBridge({ wrapper }, route(InputType.TYPE_CLASS_TEXT), 2, 2)
            bridge.backspace()
            assertEquals("ab", input.value)
        }
    }

    @Test fun backspaceDeletesOneEmojiViaCodePoints() {
        val input = RecordingInput("a😀b", 3)
        bridge(input).backspace()
        assertEquals("ab", input.value)
        assertEquals(1, input.codePointDeletes)
    }

    @Test fun fallbackBackspaceDeletesBothUtf16UnitsOfEmoji() {
        val input = RecordingInput("a😀b", 3).apply { codePointDeletion = false }
        bridge(input).backspace()
        assertEquals("ab", input.value)
        assertEquals(listOf(2 to 0), input.unitDeletes)
    }

    @Test fun backspaceRepairsSelectionOrCursorThatBisectsEmoji() {
        val cursor = RecordingInput("a😀b", 2)
        bridge(cursor).backspace()
        assertEquals("ab", cursor.value)
        assertEquals(listOf(1 to 1), cursor.unitDeletes)

        val selection = RecordingInput("a😀b", 2, 3)
        bridge(selection).backspace()
        assertEquals("ab", selection.value)
    }

    @Test fun cursorMovementCollapsesSelectionAndClampsToCodePointBoundaries() {
        val input = RecordingInput("a😀bc", 1, 3)
        val bridge = bridge(input)
        bridge.moveCursorBy(1)
        assertEquals(3, input.start)
        bridge.moveCursorBy(-1)
        assertEquals(1, input.start)
        bridge.moveCursorBy(Int.MIN_VALUE)
        assertEquals(0, input.start)
        bridge.moveCursorBy(Int.MAX_VALUE)
        assertEquals(5, input.start)
    }

    @Test fun pairedSymbolsPlaceCursorInsideWithAbsoluteOrRelativeReadback() {
        for (extracted in listOf(true, false)) {
            val input = RecordingInput("a", 1).apply { extracts = extracted }
            bridge(input).commit("（）", cursorInsidePair = true)
            assertEquals("a（）", input.value)
            assertEquals(2, input.start)
        }
    }

    @Test fun privateFieldsDelegateDeletionAndMovementWithoutReadingText() {
        val text = InputType.TYPE_CLASS_TEXT
        val types = listOf(
            route(text or InputType.TYPE_TEXT_VARIATION_PASSWORD),
            route(text or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD),
            route(text or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD),
            route(InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD),
        )
        for (route in types) {
            val input = RecordingInput("a😀b", 4).apply { rejectReads = true }
            val bridge = EditorActionBridge({ input }, route, 4, 4)
            assertEquals(null, bridge.beginCursorDrag())
            bridge.moveCursorBy(-1)
            bridge.backspace()
            assertEquals("ab", input.value)
            bridge.moveCursorBy(1)
            assertEquals(2, input.start)
            input.setSelection(0, 1)
            bridge.updateSelection(0, 1)
            bridge.backspace()
            assertEquals("b", input.value)
            bridge.updateSelection(0, 0)
            bridge.commit("[]", cursorInsidePair = true)
            assertEquals("[]b", input.value)
            assertEquals(1, input.start)
        }
    }

    private fun bridge(input: RecordingInput) = EditorActionBridge({ input }, route(InputType.TYPE_CLASS_TEXT), input.start, input.end)

    private fun route(type: Int, options: Int = 0) = EditorRoute.from(EditorInfo().apply { inputType = type; imeOptions = options })
}

internal class RecordingInput(var value: String = "", var start: Int = 0, var end: Int = start) : InputConnectionWrapper(null, false) {
    var codePointDeletion = true
    var extracts = true
    var rejectReads = false
    var acceptCommit = true
    var ignoreCommit = false
    var throwOnCommit = false
    var codePointDeletes = 0
    val unitDeletes = mutableListOf<Pair<Int, Int>>()
    val actions = mutableListOf<Int>()
    val composing = mutableListOf<String>()
    private var composingRange: IntRange? = null

    override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence {
        check(!rejectReads)
        return value.substring(maxOf(0, minOf(start, end) - n), minOf(start, end))
    }
    override fun getTextAfterCursor(n: Int, flags: Int): CharSequence {
        check(!rejectReads)
        return value.substring(maxOf(start, end), minOf(value.length, maxOf(start, end) + n))
    }
    override fun getSelectedText(flags: Int): CharSequence {
        check(!rejectReads)
        return value.substring(minOf(start, end), maxOf(start, end))
    }
    override fun getSurroundingText(beforeLength: Int, afterLength: Int, flags: Int): SurroundingText? {
        check(!rejectReads)
        if (!extracts) return null
        val offset = (minOf(start, end) - beforeLength).coerceAtLeast(0)
        val limit = (maxOf(start, end) + afterLength).coerceAtMost(value.length)
        return SurroundingText(value.substring(offset, limit), start - offset, end - offset, offset)
    }

    override fun takeSnapshot(): TextSnapshot? {
        check(!rejectReads)
        return null
    }
    override fun getExtractedText(request: ExtractedTextRequest?, flags: Int): ExtractedText? {
        check(!rejectReads)
        return if (!extracts) null else ExtractedText().apply {
            text = value
            selectionStart = start
            selectionEnd = end
            partialStartOffset = -1
            partialEndOffset = -1
        }
    }

    override fun setSelection(start: Int, end: Int): Boolean {
        this.start = start
        this.end = end
        return true
    }

    override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean {
        if (!codePointDeletion) return false
        codePointDeletes++
        val left = if (start == 0) 0 else Character.offsetByCodePoints(value, start, -1)
        replace(left, start, "")
        return true
    }

    override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
        unitDeletes += beforeLength to afterLength
        replace(start - beforeLength, end + afterLength, "")
        return true
    }

    override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
        check(!throwOnCommit)
        if (!acceptCommit) return false
        if (ignoreCommit) return true
        replaceEditingRange(text.toString())
        composingRange = null
        return true
    }

    override fun replaceText(start: Int, end: Int, text: CharSequence, newCursorPosition: Int, textAttribute: TextAttribute?): Boolean {
        check(!throwOnCommit)
        if (!acceptCommit) return false
        if (ignoreCommit) return true
        composingRange = null
        replace(start, end, text.toString())
        return true
    }

    override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean {
        val offset = composingRange?.first ?: minOf(start, end)
        replaceEditingRange(text.toString())
        composingRange = offset until start
        composing += text.toString()
        return true
    }

    override fun finishComposingText(): Boolean { composingRange = null; return true }
    override fun beginBatchEdit() = true
    override fun endBatchEdit() = true
    override fun sendKeyEvent(event: KeyEvent): Boolean {
        if (event.action == KeyEvent.ACTION_DOWN) {
            val left = minOf(start, end)
            val right = maxOf(start, end)
            when (event.keyCode) {
                KeyEvent.KEYCODE_DEL -> if (left != right) replace(left, right, "") else if (left > 0) {
                    replace(Character.offsetByCodePoints(value, left, -1), left, "")
                }
                KeyEvent.KEYCODE_DPAD_LEFT -> {
                    val caret = if (left != right || left == 0) left else Character.offsetByCodePoints(value, left, -1)
                    setSelection(caret, caret)
                }
                KeyEvent.KEYCODE_DPAD_RIGHT -> {
                    val caret = if (left != right || right == value.length) right else Character.offsetByCodePoints(value, right, 1)
                    setSelection(caret, caret)
                }
                KeyEvent.KEYCODE_ENTER -> replace(left, right, "\n")
                else -> if (event.unicodeChar > 0) replace(left, right, String(Character.toChars(event.unicodeChar)))
            }
        }
        return true
    }
    override fun performEditorAction(editorAction: Int): Boolean = actions.add(editorAction)

    private fun replaceEditingRange(text: String) {
        val range = composingRange
        if (range == null) replace(minOf(start, end), maxOf(start, end), text)
        else replace(range.first, range.last + 1, text)
    }

    private fun replace(from: Int, to: Int, text: String) {
        value = value.replaceRange(from, to, text)
        setSelection(from + text.length, from + text.length)
    }
}
