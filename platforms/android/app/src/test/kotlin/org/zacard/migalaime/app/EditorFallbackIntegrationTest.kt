package org.zacard.migalaime.app

import android.text.InputFilter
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
import java.lang.reflect.InvocationHandler
import java.lang.reflect.Method
import java.lang.reflect.Proxy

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
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            f.coordinator.accept(KeyboardAction.Text("x"))
            f.flush()
            transport.drainApp()
            assertEquals(listOf("key", "key"), transport.dispatched)
            assertTrue(transport.appResults.first())
            assertEquals("abcdexf", edit.text.toString())
        }
    }

    @Test fun plainLegacyEditTextAcceptsWholeAndSegmentedCandidates() {
        for (segmented in listOf(false, true)) {
            val edit = editor()
            val transport = QueuedConnection(edit.connection(), Readback.Relative)
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                assertEquals("abcdef", edit.text.toString())
                assertTrue(transport.dispatched.isEmpty())
                val baseline = f.rows()
                if (segmented) {
                    f.select("中")
                    f.flush()
                    assertEquals("abcde中f", edit.text.toString())
                    assertEquals(baseline, f.rows())
                    f.coordinator.updateSelection(transport, 5, 5, 6, 6)
                    f.select("国")
                } else f.select("中国")
                f.flush()
                assertEquals("abcde中国f", edit.text.toString())
                assertEquals(List(if (segmented) 2 else 1) { "commit" }, transport.dispatched)
                assertEquals(listOf("中国\tzhong guo\t${if (segmented) 2 else 1}"), f.rows())
            }
        }
    }

    @Test fun legacyCanDispatchWithoutReadbackButDoesNotLearnOrRetry() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.None).apply { drainOnRead = false }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abcdef", edit.text.toString())
            assertTrue(f.rows().isEmpty())
            assertFalse(f.state.composition.active)
            transport.drainApp()
            assertEquals(listOf(true), transport.appResults)
            assertEquals("abcde中国f", edit.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun legacyReportedAppSpanBlocksUntilEditorReportsCompletion() {
        val edit = editor()
        val real = edit.connection()
        val transport = QueuedConnection(real, Readback.Relative)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            f.coordinator.updateSelection(transport, 5, 5, 5, 5, 1, 3)
            f.select("中国")
            f.flush()
            assertRetained(f, edit, transport)
            assertEquals(1, f.editorComposing)
            assertEquals(1, BaseInputConnection.getComposingSpanStart(edit.text))
            real.finishComposingText()
            f.coordinator.updateSelection(transport, 5, 5, 5, 5)
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abcde中国f", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun legacyCannotPreventSpanFirstCreatedAfterDispatch() {
        val edit = editor()
        val real = edit.connection()
        val transport = QueuedConnection(real, Readback.Relative)
        transport.beforeCommit = { assertTrue(real.setComposingRegion(1, 3)) }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("a中国def", edit.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun legacyReplacesSelectionObservedWithoutASelectionCallbackViaCommitText() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.Relative)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            edit.setSelection(3, 5)
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abc中国f", edit.text.toString())
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RelativeEditorFallbackIntegrationTest : EditorFallbackIntegrationTest() {
    @Test fun selectedRangeReplacesSelectionCleanlyViaCommitText() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(3, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 3, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abc中国fgh", edit.text.toString())
            assertFalse(f.state.composition.active)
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
                assertEquals(0, f.rejectedCandidates)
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

    @Test fun ordinaryApi34EditorAcceptsCandidateWithAbsoluteOffset() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("replace:5:5"), transport.dispatched)
            assertEquals("abcde中国f", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun ordinaryApi34UsesOneCommitAtACheckedRelativeCaret() {
        for (mode in listOf(Readback.Relative, Readback.Separate)) {
            val edit = editor()
            val transport = QueuedConnection(edit.connection(), mode)
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                val baseline = f.rows()
                f.select("中国")
                f.flush()
                assertEquals(listOf("commit"), transport.dispatched)
                assertEquals("abcde中国f", edit.text.toString())
                val frequency = baseline.singleOrNull()?.substringAfterLast('\t')?.toInt() ?: 0
                assertEquals(listOf("中国\tzhong guo\t${frequency+1}"), f.rows())
            }
        }
    }

    @Test fun asynchronousPunctuationStaysAfterChoiceAndLearnsOnce() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.Absolute).apply { drainOnRead = false }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.coordinator.accept(KeyboardAction.Text("，"))
            f.flush()
            assertTrue(f.rows().isEmpty())
            transport.drainApp()
            assertEquals("abcde中国，f", edit.text.toString())
            repeat(2) { f.coordinator.updateSelection(transport, 5, 5, 8, 8) }
            f.flush()
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun delayedEnglishCompletionRequiresExactReadback() {
        val input = RecordingInput()
        val transport = QueuedConnection(input, Readback.Absolute)
        Fixture(transport, 0).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            "hel".forEach { f.coordinator.accept(KeyboardAction.Text(it.toString())) }
            f.flush()
            transport.drainApp()
            transport.drainOnRead = false
            f.select("hello")
            f.flush()
            assertEquals("hel", input.value)
            assertTrue(f.rows().isEmpty())
            transport.drainApp()
            repeat(2) { f.coordinator.updateSelection(transport, 3, 3, 5, 5) }
            f.flush()
            assertEquals("hello", input.value)
            assertEquals(listOf("hello\t@en\t1"), f.rows())
        }
    }

    @Test fun delegatedBackspaceCancelsPendingLearning() {
        val edit = editor()
        val input = object : InputConnectionWrapper(edit.connection(), false) {
            override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence? = null
        }
        val transport = QueuedConnection(input, Readback.Absolute).apply { drainOnRead = false }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            transport.drainApp()
            assertEquals("abcde中国f", edit.text.toString())
            f.coordinator.accept(KeyboardAction.Backspace)
            f.flush()
            assertEquals(listOf("key", "key"), transport.dispatched.takeLast(2))
            f.coordinator.updateSelection(transport, 5, 5, 7, 7)
            f.flush()
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun asynchronousInsertLearnsOnceOnlyAfterExactReadback() {
        for (mode in listOf(Readback.Absolute, Readback.Relative, Readback.None)) {
            val edit = editor()
            val transport = QueuedConnection(edit.connection(), mode).apply { drainOnRead = false }
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                val prior = f.rows().singleOrNull()?.substringAfterLast('\t')?.toInt() ?: 0
                f.select("中国")
                f.flush()
                assertEquals(prior, f.rows().singleOrNull()?.substringAfterLast('\t')?.toInt() ?: 0)
                transport.drainApp()
                assertEquals("abcde中国f", edit.text.toString())
                repeat(2) { f.coordinator.updateSelection(transport, 5, 5, 7, 7) }
                f.flush()
                val expected = if (mode == Readback.None) prior else prior + 1
                assertEquals(expected, f.rows().singleOrNull()?.substringAfterLast('\t')?.toInt() ?: 0)
            }
        }
    }

    @Test fun callbackAloneCannotConfirmRejectedOrRewrittenContent() {
        for (accept in listOf(false, true)) {
            val edit = editor()
            val transport = QueuedConnection(edit.connection(), Readback.Absolute).apply {
                drainOnRead = false
                appAcceptsReplace = accept
            }
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                transport.drainApp()
                if (accept) {
                    edit.setText("abcde中美f")
                    edit.setSelection(7)
                }
                f.coordinator.updateSelection(transport, 5, 5, 7, 7)
                f.flush()
                assertTrue(f.rows().isEmpty())
            }
        }
    }

    @Test fun ordinaryApi34DispatchesCleanlyWithoutReadbackAndSkipsLearning() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.None)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abcde中国f", edit.text.toString())
            assertTrue(f.rows().isEmpty())
            assertEquals(0, f.rejectedCandidates)
        }
    }

    @Test fun ordinaryApi34BlocksRelativeFallbackAtAReportedAppSpan() {
        val edit = editor()
        val real = edit.connection()
        val transport = QueuedConnection(real, Readback.Relative)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            f.coordinator.updateSelection(transport, 5, 5, 5, 5, 1, 3)
            f.select("中国")
            f.flush()
            assertRetained(f, edit, transport)
            assertEquals(1, f.editorComposing)
        }
    }

    @Test fun ordinaryApi34BlocksAnObservedCaretInsideASurrogatePair() {
        val edit = editor().apply { setText("abcd😀fgh"); setSelection(5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertTrue(transport.dispatched.isEmpty())
            assertEquals("abcd😀fgh", edit.text.toString())
            assertTrue(f.state.composition.active)
            assertEquals(1, f.caretRequired)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun stockReplaceCanClampOrSplitANewSurrogatePairAfterDispatchWithoutLearning() {
        for ((rewritten, expected) in listOf("abc" to "abc中国", "abcd😀fgh" to "abcd\uD83D中国\uDE00fgh")) {
            val edit = editor()
            val transport = QueuedConnection(edit.connection(), Readback.Absolute)
            transport.beforeReplace = { edit.setText(rewritten); edit.setSelection(1) }
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                assertEquals(listOf("replace:5:5"), transport.dispatched)
                assertEquals(expected, edit.text.toString())
                assertEquals(0, f.rejectedCandidates)
                assertTrue(f.rows().isEmpty())
            }
        }
    }

    @Test fun frameworkInterfaceDefaultMayReplaceChangedAppSelectionWithoutLearning() {
        val edit = editor()
        val real = edit.connection()
        // The Android compile stubs omit this JDK 17 host test API.
        val invokeDefault = InvocationHandler::class.java.getMethod(
            "invokeDefault", Any::class.java, Method::class.java, Array<Any>::class.java,
        )
        val defaults = Proxy.newProxyInstance(InputConnection::class.java.classLoader,
            arrayOf(InputConnection::class.java)) { proxy, method, args ->
            if (method.name == "replaceText") invokeDefault.invoke(null, proxy, method, args.orEmpty())
            else method.invoke(real, *args.orEmpty())
        } as InputConnection
        val transport = QueuedConnection(defaults, Readback.Absolute)
        transport.beforeReplace = { edit.setText("abc"); edit.setSelection(1, 3) }
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("replace:5:5"), transport.dispatched)
            assertEquals("a中国", edit.text.toString())
            assertEquals(0, f.rejectedCandidates)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun directUnicodeAndDictationReplaceActiveSelectionCleanly() {
        val edit = focusedCheckedEditor().apply { setText("abcdefgh"); setSelection(3, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Absolute)
        Fixture(transport, 3, 5).use { f ->
            f.coordinator.accept(KeyboardAction.Text("，"))
            f.flush()
            assertEquals("abc，fgh", edit.text.toString())
            edit.setSelection(1, 3)
            f.coordinator.updateSelection(transport, 4, 4, 1, 3)
            f.coordinator.commitDictation("语音")
            f.flush()
            assertEquals("a语音，fgh", edit.text.toString())
            assertEquals(listOf("commit", "commit"), transport.dispatched)
        }
    }

    @Test fun explicitInsertionWinsOverAppSpanInstalledAfterDispatch() {
        for ((index, span) in listOf(1 to 3, 5 to 6, 4 to 6).withIndex()) {
            val (start, end) = span
            val edit = editor()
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
            assertEquals(1, f.contextChanged)
            f.coordinator.updateSelection(transport, 5, 5, 2, 2)
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals("ab中国cdef", edit.text.toString())
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun blockedTailCanBeRetriedWithoutRepeatingTheConfirmedPrefix() {
        val edit = editor()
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
    @Test fun ordinaryEditorFiltersOnlyLearnFullyAcceptedCandidates() {
        for ((limit, expected) in listOf(6 to "abcdef", 7 to "abcde中f", 8 to "abcde中国f")) {
            val edit = editor().apply { filters = arrayOf(InputFilter.LengthFilter(limit)) }
            val transport = QueuedConnection(edit.connection(), Readback.Absolute)
            Fixture(transport, 5).use { f ->
                f.typePhrase()
                f.select("中国")
                f.flush()
                assertEquals(expected, edit.text.toString())
                assertEquals(1, transport.dispatched.size)
                assertEquals(if (limit == 8) listOf("中国\tzhong guo\t1") else emptyList(), f.rows())
            }
        }
    }

    @Test fun focusChangesAfterCandidateComputationDropPendingWriteToStockEditor() {
        val old = editor()
        val next = editor().apply { setText("next"); setSelection(4) }
        val transport = QueuedConnection(old.connection(), Readback.Absolute)
        Fixture(transport, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.worker.drain()
            f.start(next.connection(), 4)
            f.coordinator.updateSelection(transport, 5, 5, 4, 4, 1, 3)
            f.flush()
            assertTrue(transport.dispatched.isEmpty())
            assertEquals("abcdef", old.text.toString())
            assertEquals("next", next.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun unavailableReadbackCommitsCleanlyWithoutLearningAndExplicitClearWorks() {
        val edit = editor()
        val transport = QueuedConnection(edit.connection(), Readback.None)
        Fixture(transport, -1).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("abcde中国f", edit.text.toString())
            assertFalse(f.state.composition.active)
            assertTrue(f.rows().isEmpty())
            // Explicit clear discards uncommitted preedit cleanly without dispatching.
            f.typePhrase()
            f.coordinator.accept(KeyboardAction.Clear)
            f.flush()
            assertFalse(f.state.composition.active)
            assertEquals("abcde中国f", edit.text.toString())
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun relativeSelectedTextAndDictationReplaceSelectionViaCommitText() {
        val edit = editor().apply { setSelection(2, 5) }
        val transport = QueuedConnection(edit.connection(), Readback.Relative)
        Fixture(transport, 2, 5).use { f ->
            f.typePhrase()
            f.select("中国")
            f.flush()
            assertEquals(listOf("commit"), transport.dispatched)
            assertEquals("ab中国f", edit.text.toString())
        }
        val edit2 = editor().apply { setSelection(2, 5) }
        val transport2 = QueuedConnection(edit2.connection(), Readback.Relative)
        Fixture(transport2, 2, 5).use { f ->
            f.coordinator.commitDictation("语音")
            f.flush()
            assertEquals(listOf("commit"), transport2.dispatched)
            assertEquals("ab语音f", edit2.text.toString())
        }
    }

    internal fun assertRetained(f: Fixture, edit: EditText, transport: QueuedConnection) {
        assertEquals("abcdef", edit.text.toString())
        assertEquals(listOf(8, 1, 4, 6), f.state.composition.digits)
        assertTrue(f.state.composition.candidates.any { it.text == "中国" })
        assertTrue(f.rows().isEmpty())
        assertEquals(1, f.blockedCommits + f.caretRequired + f.editorComposing)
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

    internal enum class Readback { Absolute, Relative, Separate, None }

    // IME calls receive a transport receipt. App commands run on a separate
    // simulated queue against a real framework EditText input connection.
    internal class QueuedConnection(private val app: InputConnection, private val readback: Readback) :
        InputConnectionWrapper(app, false) {
        private val appQueue = ArrayDeque<() -> Boolean>()
        val dispatched = mutableListOf<String>()
        val appResults = mutableListOf<Boolean>()
        var dispatchReplace = true
        var appAcceptsReplace = true
        var drainOnRead = true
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
        override fun finishComposingText() = enqueue("finish") { app.finishComposingText() }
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
            if (drainOnRead) drainApp()
            if (readback in listOf(Readback.None, Readback.Separate)) return null
            val text = app.getSurroundingText(beforeLength, afterLength, flags) ?: return null
            return if (readback == Readback.Absolute) text else SurroundingText(text.text, text.selectionStart, text.selectionEnd, -1)
        }
        override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence? {
            if (drainOnRead) drainApp()
            return if (readback == Readback.None) null else app.getTextBeforeCursor(n, flags)
        }
        override fun getTextAfterCursor(n: Int, flags: Int): CharSequence? {
            if (drainOnRead) drainApp()
            return if (readback == Readback.None) null else app.getTextAfterCursor(n, flags)
        }
        override fun getSelectedText(flags: Int): CharSequence? {
            if (drainOnRead) drainApp()
            return if (readback == Readback.None) null else app.getSelectedText(flags)
        }
    }
}
