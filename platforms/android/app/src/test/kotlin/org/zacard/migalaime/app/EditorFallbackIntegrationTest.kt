package org.zacard.migalaime.app

import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.SurroundingText
import android.view.inputmethod.TextAttribute
import android.widget.EditText
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.zacard.migalaime.app.EditorConnectionIntegrationTest.Fixture
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.Panels

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class LegacyEditorFallbackIntegrationTest : EditorFallbackIntegrationTest() {
    @Test fun plainLegacyEditTextAllowsKeyboardFallbackAtItsCurrentSelection() {
        val edit = editor()
        val input = edit.connection()
        val transport = QueuedConnection(input, Readback.None)
        transport.dispatchKeyTo = { key ->
            when (key.action) {
                KeyEvent.ACTION_DOWN -> edit.onKeyDown(key.keyCode, key)
                KeyEvent.ACTION_UP -> edit.onKeyUp(key.keyCode, key)
                else -> false
            }
        }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals("abcdef", edit.text.toString())
            assertTrue(f.state.composition.active)
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            f.coordinator.accept(KeyboardAction.Text("x"))
            f.flush()
            transport.drainApp()
            assertEquals(listOf("key", "key"), transport.dispatched)
            assertTrue(transport.appResults.first())
            assertEquals("abcdexf", edit.text.toString())
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RelativeEditorFallbackIntegrationTest : EditorFallbackIntegrationTest() {
    @Test fun selectedRangeNeverDispatchesUnicodeEvenWhenAppRewritesItAndCandidateCanBeRetried() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(3, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        // This is the mutation that the frozen implementation triggered by dispatching [3,5).
        transport.beforeReplace = { edit.setText("abcXYfgh"); edit.setSelection(3, 5) }
        Fixture(transport, 3, 5).use { f ->
            f.typePhrase()
            val original = f.state.composition
            f.select("中国")
            f.flush()
            assertTrue(transport.dispatched.isEmpty())
            assertEquals("abcdefgh", edit.text.toString())
            assertEquals(original, f.state.composition)
            assertEquals(1, f.caretRequired)
            assertTrue(f.rows().isEmpty())

            edit.setText("abcXYfgh")
            edit.setSelection(3, 5)
            assertEquals("abcXYfgh", edit.text.toString())
            edit.setSelection(5)
            transport.beforeReplace = {}
            f.coordinator.updateSelection(transport, 3, 5, 5, 5)
            assertEquals(original, f.state.composition)
            f.select("中国")
            f.flush()
            assertEquals(listOf("replace:5:5"), transport.dispatched)
            assertEquals("abcXY中国fgh", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun collapsedRangeIsRejectedAtExecutionAfterShorteningSurrogateSelectionOrFocusChange() {
        for ((change, expected) in listOf("shortened" to "abc", "surrogate" to "abcd😀fgh",
            "selection" to "abcdefgh", "focus" to "abcdefgh", "connection" to "abcdefgh",
            "closed" to "abcdefgh")) {
            val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(5) }
            val real = edit.connection()
            val transport = QueuedConnection(real, Readback.Absolute)
            transport.beforeReplace = {
                when (change) {
                    "shortened" -> { edit.setText(expected); edit.setSelection(1, 3) }
                    "surrogate" -> { edit.setText(expected); edit.setSelection(5) }
                    "selection" -> edit.setSelection(3, 5)
                    "focus" -> edit.clearFocus()
                    "connection" -> edit.connection()
                    "closed" -> real.closeConnection()
                }
            }
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                assertEquals(listOf("replace:5:5"), transport.dispatched)
                assertEquals(listOf(false), transport.appResults)
                assertEquals(expected, edit.text.toString())
                assertTrue(f.rows().isEmpty())
                assertEquals(1, f.rejectedCandidates)
            }
        }
    }

    @Test fun sameCaretAfterAppRewriteAllowsInsertionButCannotConfirmLearning() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        transport.beforeReplace = { edit.setText("abcXYfgh"); edit.setSelection(5) }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("replace:5:5"), transport.dispatched)
            assertEquals(listOf(true), transport.appResults)
            assertEquals("abcXY中国fgh", edit.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun checkedConnectionDeclinesNonEmptyRangeAndPrivateEditorsDoNotAdvertise() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(3, 5) }
        val info = EditorInfo()
        val input = checkNotNull(edit.onCreateInputConnection(info))
        assertTrue(info.extras.getBoolean(CHECKED_INSERTION))
        assertFalse(input.replaceText(3, 5, "中国", 1, null))
        assertEquals("abcdefgh", edit.text.toString())
        assertEquals(3, edit.selectionStart)
        assertEquals(5, edit.selectionEnd)

        edit.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        val privateInfo = EditorInfo()
        assertTrue(edit.onCreateInputConnection(privateInfo) != null)
        assertFalse(privateInfo.extras?.getBoolean(CHECKED_INSERTION) == true)
    }

    @Test fun ordinaryApi34EditorWithAbsoluteOffsetGetsNoUnicodeEdit() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 5, checkedInsertion = false).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertRetained(f, edit, transport)
        }
    }

    @Test fun directUnicodeAndDictationAlsoPreserveActiveSelection() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(3, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 3, 5).use { f ->
            f.coordinator.accept(KeyboardAction.Text("，"))
            f.coordinator.commitDictation("语音")
            f.flush()
            assertTrue(transport.dispatched.isEmpty())
            assertEquals("abcdefgh", edit.text.toString())
            assertEquals(2, f.caretRequired)
        }
    }

    @Test fun explicitInsertionWinsOverAppSpanInstalledAfterDispatch() {
        for ((index, span) in listOf(1 to 3, 5 to 6, 4 to 6).withIndex()) {
            val (start, end) = span
            val edit = focusedCheckedEditor().apply { setText("abcdef"); setSelection(5) }
            val real = edit.connection()
            val transport = QueuedConnection(real, Readback.Absolute)
            transport.beforeReplace = { assertTrue(real.setComposingRegion(start, end)) }
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                assertEquals(listOf("replace:5:5"), transport.dispatched)
                assertEquals(listOf(true), transport.appResults)
                assertEquals("abcde中国f", edit.text.toString())
                assertEquals(listOf("中国\tzhong guo\t${index + 1}"), f.rows())
            }
        }
    }

    @Test fun rejectedOrUnexecutedReplaceNeverFallsBackAndDoesNotLearn() {
        for (dispatchAccepted in listOf(false, true)) {
            val edit = focusedCheckedEditor().apply { setText("abcdef"); setSelection(5) }
            val transport = QueuedConnection(edit.connection(), Readback.Absolute)
            transport.dispatchReplace = dispatchAccepted
            transport.appAcceptsReplace = false
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                assertEquals(listOf("replace:5:5"), transport.dispatched)
                assertEquals(if (dispatchAccepted) listOf(false) else emptyList(), transport.appResults)
                assertEquals("abcdef", edit.text.toString())
                assertEquals(emptyList<String>(), f.rows())
                assertEquals(!dispatchAccepted, f.state.composition.active)
            }
        }
    }

    @Test fun movedSelectionWithoutCallbackRetainsCandidateThenNewInputUsesNewSelection() {
        val edit = focusedCheckedEditor().apply { setText("abcdef"); setSelection(5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            edit.setSelection(2)
            f.select("中国")
            f.flush()
            assertEquals("abcdef", edit.text.toString())
            assertTrue(f.state.composition.active)
            assertTrue(transport.dispatched.isEmpty())
            f.coordinator.updateSelection(transport, 5, 5, 2, 2)
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals("ab中国cdef", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun blockedTailCanBeRetriedWithoutRepeatingTheConfirmedPrefix() {
        val edit = focusedCheckedEditor().apply { setText("abcdef"); setSelection(5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中")
            f.flush()
            assertEquals("abcde中f", edit.text.toString())
            assertTrue(f.rows().isEmpty())
            val tail = f.state.composition
            transport.dispatchReplace = false
            f.select("国")
            f.flush()
            assertEquals(tail, f.state.composition)
            assertEquals("abcde中f", edit.text.toString())
            transport.dispatchReplace = true
            f.select("国")
            f.flush()
            assertEquals("abcde中国f", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun directUnicodeAndDictationShareTheExplicitRangeWithoutLearning() {
        for (dictated in listOf(false, true)) {
            val edit = focusedCheckedEditor().apply { setText("abcdef"); setSelection(5) }
            val real = edit.connection()
            val transport = QueuedConnection(real, Readback.Absolute)
            transport.beforeReplace = { assertTrue(real.setComposingRegion(1, 3)) }
            Fixture(transport, 5).use { f ->
                val value = if (dictated) "语音" else "，"
                if (dictated) f.coordinator.commitDictation(value)
                else f.coordinator.accept(KeyboardAction.Text(value))
                f.flush()
                assertEquals(listOf("replace:5:5"), transport.dispatched)
                assertEquals("abcde${value}f", edit.text.toString())
                f.typePhrase()
                assertTrue(f.rows().isEmpty())
            }
        }
    }
}

abstract class EditorFallbackIntegrationTest {
    @Test fun appRejectsFinishDespiteDispatchReceiptWithRelativeReadback() = rejectedFinish(Readback.Relative)

    @Test fun appRejectsFinishDespiteDispatchReceiptWithoutReadback() = rejectedFinish(Readback.None)

    private fun rejectedFinish(readback: Readback) {
        val edit = editor()
        val real = edit.connection()
        val transport = QueuedConnection(real, readback)
        transport.appAcceptsFinish = false
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            f.select("中国")
            f.flush()
            transport.drainApp()
            assertRetained(f, edit, transport)
            assertEquals(1, BaseInputConnection.getComposingSpanStart(edit.text))
        }
    }

    @Test fun appRestartsComposingAfterReadbackBeforeCommitWouldExecute() {
        val edit = editor()
        val real = edit.connection()
        val transport = QueuedConnection(real, Readback.Relative)
        transport.beforeCommit = { assertTrue(real.setComposingRegion(1, 3)) }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            transport.drainApp()
            assertRetained(f, edit, transport)
        }
    }

    @Test fun repeatedSelectionAndZeroRetainNativeCandidatesAndExplicitClearWorks() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.None)
        Fixture(transport, -1).use { f ->
            f.typePhrase()
            val before = f.state.composition
            f.select("中国")
            f.select("中")
            f.coordinator.accept(KeyboardAction.Digit(0))
            f.flush()
            assertEquals(before, f.state.composition)
            assertEquals(3, f.blockedCommits)
            assertTrue(transport.dispatched.isEmpty())
            f.coordinator.accept(KeyboardAction.Clear)
            f.flush()
            assertFalse(f.state.composition.active)
            assertEquals("abcdef", edit.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun relativeSelectedTextAndDictationArePreservedWhenReplacementIsUnavailable() {
        val edit = editor().apply { setSelection(2, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Relative)
        Fixture(transport, 2, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertRetained(f, edit, transport)
            assertEquals(2, edit.selectionStart)
            assertEquals(5, edit.selectionEnd)
        }
        Fixture(transport, 2, 5).use { f ->
            f.coordinator.commitDictation("语音")
            f.flush()
            assertEquals("abcdef", edit.text.toString())
            assertTrue(transport.dispatched.isEmpty())
            assertEquals(1, f.blockedCommits + f.caretRequired)
        }
    }

    internal fun assertRetained(f: Fixture, edit: EditText, transport: QueuedConnection) {
        assertEquals("abcdef", edit.text.toString())
        assertEquals(listOf(8, 1, 4, 6), f.state.composition.digits)
        assertTrue(f.state.composition.candidates.any { it.text == "中国" })
        assertTrue(f.rows().isEmpty())
        assertEquals(1, f.blockedCommits + f.caretRequired)
        assertTrue(transport.dispatched.isEmpty())
        assertTrue(transport.appResults.isEmpty())
    }

    internal fun Fixture.typePhrase() { type("8146"); flush() }

    protected fun editor() = EditText(RuntimeEnvironment.getApplication()).apply {
        inputType = InputType.TYPE_CLASS_TEXT
        setText("abcdef")
        setSelection(5)
    }

    protected fun EditText.connection() = checkNotNull(onCreateInputConnection(EditorInfo()))

    internal enum class Readback { Absolute, Relative, None }

    // IME calls receive a transport receipt. App commands run on a separate
    // simulated queue against a real framework EditText input connection.
    internal class QueuedConnection(private val app: InputConnection, private val readback: Readback) :
        InputConnectionWrapper(app, false) {
        private val appQueue = ArrayDeque<() -> Boolean>()
        val dispatched = mutableListOf<String>()
        val appResults = mutableListOf<Boolean>()
        var appAcceptsFinish = true
        var dispatchReplace = true
        var appAcceptsReplace = true
        var beforeCommit: () -> Unit = {}
        var beforeReplace: () -> Unit = {}
        var dispatchKeyTo: (KeyEvent) -> Boolean = { app.sendKeyEvent(it) }

        fun drainApp() { while (appQueue.isNotEmpty()) appResults += appQueue.removeFirst()() }

        private fun enqueue(operation: String, command: () -> Boolean): Boolean {
            dispatched += operation
            appQueue += command
            return true
        }

        override fun beginBatchEdit() = enqueue("begin") { app.beginBatchEdit() }
        override fun endBatchEdit() = enqueue("end") { app.endBatchEdit() }
        override fun finishComposingText() = enqueue("finish") { appAcceptsFinish && app.finishComposingText() }
        override fun commitText(text: CharSequence, newCursorPosition: Int) = enqueue("commit") {
            beforeCommit()
            app.commitText(text, newCursorPosition)
        }
        override fun sendKeyEvent(event: KeyEvent) = enqueue("key") { dispatchKeyTo(event) }
        override fun replaceText(start: Int, end: Int, text: CharSequence, newCursorPosition: Int, textAttribute: TextAttribute?): Boolean {
            if (!dispatchReplace) {
                dispatched += "replace:$start:$end"
                return false
            }
            return enqueue("replace:$start:$end") {
                beforeReplace()
                appAcceptsReplace && app.replaceText(start, end, text, newCursorPosition, textAttribute)
            }
        }

        override fun getSurroundingText(beforeLength: Int, afterLength: Int, flags: Int): SurroundingText? {
            drainApp()
            if (readback == Readback.None) return null
            val text = app.getSurroundingText(beforeLength, afterLength, flags) ?: return null
            return if (readback == Readback.Absolute) text else SurroundingText(text.text, text.selectionStart, text.selectionEnd, -1)
        }
        override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence? {
            drainApp()
            return if (readback == Readback.None) null else app.getTextBeforeCursor(n, flags)
        }
        override fun getTextAfterCursor(n: Int, flags: Int): CharSequence? {
            drainApp()
            return if (readback == Readback.None) null else app.getTextAfterCursor(n, flags)
        }
    }
}
