package org.zacard.migalaime.app

import android.os.Build
import android.text.InputFilter
import android.text.InputType
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.SurroundingText
import android.view.inputmethod.TextSnapshot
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

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RelativeEditorFallbackIntegrationTest : EditorFallbackIntegrationTest()

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class LegacyEditorFallbackIntegrationTest : EditorFallbackIntegrationTest() {
    @Test fun plainAndroid11ConnectionPreservesHiddenSpanText() {
        assertEquals(30, Build.VERSION.SDK_INT)
        val edit = editor()
        val real = edit.connection()
        Fixture(real, 5).use { fixture ->
            val baseline = fixture.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            fixture.select("中国")
            fixture.flush()
            assertEquals("abcde中国fgh", edit.text.toString())
            assertEquals(baseline.withLearning(), fixture.rows())
        }
    }
}

abstract class EditorFallbackIntegrationTest {
    @Test fun hiddenSpansBeforeAfterOrAcrossCaretPreserveAppCharacters() {
        for ((start, end) in listOf(1 to 3, 6 to 8, 4 to 6)) {
            val edit = editor()
            val real = edit.connection()
            val input = FallbackConnection(real)
            Fixture(input, 5).use { fixture ->
                val baseline = fixture.typePhrase()
                assertTrue(real.setComposingRegion(start, end))
                fixture.select("中国")
                fixture.flush()
                assertEquals("abcde中国fgh", edit.text.toString())
                assertEquals(-1, BaseInputConnection.getComposingSpanEnd(edit.text))
                assertEquals(baseline.withLearning(), fixture.rows())
                assertEquals(listOf("begin", "finish", "commit", "end"), input.edits)
            }
        }
    }

    @Test fun opaqueConnectionPreservesHiddenSpanTextAndSkipsLearning() {
        val edit = editor()
        val real = edit.connection()
        Fixture(FallbackConnection(real, opaque = true), 5).use { fixture ->
            val baseline = fixture.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            fixture.select("中国")
            fixture.flush()
            assertEquals("abcde中国fgh", edit.text.toString())
            assertEquals(-1, BaseInputConnection.getComposingSpanEnd(edit.text))
            assertEquals(baseline, fixture.rows())
            assertEquals(0, fixture.rejectedCandidates)
        }
    }

    @Test fun lateReportedSpanStopsCandidateWithoutTouchingTheEditor() {
        val edit = editor()
        val real = edit.connection()
        val input = FallbackConnection(real)
        Fixture(input, 5).use { fixture ->
            val baseline = fixture.typePhrase()
            assertTrue(real.setComposingRegion(4, 6))
            fixture.select("中国")
            fixture.worker.drain()
            fixture.coordinator.updateSelection(input, 5, 5, 5, 5, 4, 6)
            fixture.flush()
            assertEquals("abcdefgh", edit.text.toString())
            assertEquals(4, BaseInputConnection.getComposingSpanStart(edit.text))
            assertTrue(input.edits.isEmpty())
            assertEquals(baseline, fixture.rows())
        }
    }

    @Test fun ordinaryInputAndExplicitSelectionReplacementStillWork() {
        for (selected in listOf(false, true)) {
            val edit = editor()
            if (selected) edit.setSelection(4, 6)
            Fixture(FallbackConnection(edit.connection()), edit.selectionStart, edit.selectionEnd).use { fixture ->
                val baseline = fixture.typePhrase()
                fixture.select("中国")
                fixture.flush()
                assertEquals(if (selected) "abcd中国gh" else "abcde中国fgh", edit.text.toString())
                assertEquals(baseline.withLearning(), fixture.rows())
            }
        }
    }

    @Test fun cannotCommitWhenBatchOrFinishFails() {
        for (failure in listOf("batch", "rejected", "exception")) {
            val edit = editor()
            val real = edit.connection()
            val input = FallbackConnection(real, fail = failure)
            Fixture(input, 5).use { fixture ->
                val baseline = fixture.typePhrase()
                assertTrue(real.setComposingRegion(1, 3))
                fixture.select("中国")
                fixture.flush()
                assertEquals("abcdefgh", edit.text.toString())
                assertEquals(1, BaseInputConnection.getComposingSpanStart(edit.text))
                assertEquals(if (failure == "batch") listOf("begin") else listOf("begin", "finish", "end"), input.edits)
                assertEquals(baseline, fixture.rows())
                assertEquals(1, fixture.rejectedCandidates)
                assertFalse(fixture.state.composition.active)
            }
        }
    }

    @Test fun switchingConnectionDuringFinishClosesOldBatchWithoutCommitting() {
        val edit = editor()
        val real = edit.connection()
        val next = editor()
        val input = FallbackConnection(real)
        Fixture(input, 5).use { fixture ->
            val baseline = fixture.typePhrase()
            assertTrue(real.setComposingRegion(1, 3))
            input.afterFinish = { fixture.bound = next.connection() }
            fixture.select("中国")
            fixture.flush()
            assertEquals("abcdefgh", edit.text.toString())
            assertEquals("abcdefgh", next.text.toString())
            assertEquals(listOf("begin", "finish", "end"), input.edits)
            assertEquals(baseline, fixture.rows())
        }
    }

    @Test fun selectionShiftDuringFinishBlocksCommit() {
        val edit = editor()
        val real = edit.connection()
        val input = FallbackConnection(real)
        Fixture(input, 5).use { fixture ->
            val baseline = fixture.typePhrase()
            input.afterFinish = { edit.setSelection(7) }
            fixture.select("中国")
            fixture.flush()
            assertEquals("abcdefgh", edit.text.toString())
            assertEquals(7, edit.selectionStart)
            assertEquals(listOf("begin", "finish", "end"), input.edits)
            assertEquals(baseline, fixture.rows())
        }
    }

    @Test fun rejectedAndTruncatedCandidatesDoNotLearnOrRestoreEditorText() {
        for ((limit, want) in listOf(8 to "abcdefgh", 9 to "abcde中fgh")) {
            val edit = editor().apply { filters = arrayOf(InputFilter.LengthFilter(limit)) }
            Fixture(FallbackConnection(edit.connection()), 5).use { fixture ->
                val baseline = fixture.typePhrase()
                fixture.select("中国")
                fixture.flush()
                assertEquals(want, edit.text.toString())
                assertEquals(baseline, fixture.rows())
                assertEquals(1, fixture.rejectedCandidates)
                assertFalse(fixture.state.composition.active)
            }
        }
    }

    internal fun Fixture.typePhrase(): List<String> {
        type("8146")
        flush()
        return rows()
    }

    internal fun List<String>.withLearning(): List<String> {
        val key = "中国\tzhong guo\t"
        val previous = singleOrNull { it.startsWith(key) }
        val frequency = previous?.removePrefix(key)?.toInt() ?: 0
        return (filterNot { it == previous } + "$key${frequency + 1}").sorted()
    }

    protected fun editor() = EditText(RuntimeEnvironment.getApplication()).apply {
        inputType = InputType.TYPE_CLASS_TEXT
        setText("abcdefgh")
        setSelection(5)
    }

    protected fun EditText.connection() = checkNotNull(onCreateInputConnection(EditorInfo()))

    private class FallbackConnection(
        input: InputConnection,
        private val opaque: Boolean = false,
        private val fail: String? = null,
    ) : InputConnectionWrapper(input, false) {
        val edits = mutableListOf<String>()
        var afterFinish: () -> Unit = {}

        override fun takeSnapshot(): TextSnapshot? = null
        override fun getSurroundingText(beforeLength: Int, afterLength: Int, flags: Int): SurroundingText? {
            if (opaque) return null
            val result = super.getSurroundingText(beforeLength, afterLength, flags) ?: return null
            return SurroundingText(result.text, result.selectionStart, result.selectionEnd, -1)
        }
        override fun getTextBeforeCursor(n: Int, flags: Int) = if (opaque) null else super.getTextBeforeCursor(n, flags)
        override fun getTextAfterCursor(n: Int, flags: Int) = if (opaque) null else super.getTextAfterCursor(n, flags)
        override fun beginBatchEdit(): Boolean {
            edits += "begin"
            return fail != "batch" && super.beginBatchEdit()
        }
        override fun finishComposingText(): Boolean {
            edits += "finish"
            if (fail == "exception") error("Editor could not finish composing")
            if (fail == "rejected") return false
            return super.finishComposingText().also { afterFinish() }
        }
        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            edits += "commit"
            return super.commitText(text, newCursorPosition)
        }
        override fun endBatchEdit(): Boolean {
            edits += "end"
            return super.endBatchEdit()
        }
    }
}
