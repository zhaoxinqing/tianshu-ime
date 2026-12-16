package org.zacard.migalaime.app

import android.view.inputmethod.ExtractedText
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.SurroundingText
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.app.EditorConnectionIntegrationTest.Fixture
import org.zacard.migalaime.spi.KeyboardAction.*
import org.zacard.migalaime.spi.Panels

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UnreadableEditorTest {
    private class Host(val editor: RecordingInput = RecordingInput("xy", 2)) : InputConnectionWrapper(editor, false) {
        val attempts = mutableListOf<String>()
        var reject = ""
        var readable = false
        override fun getSurroundingText(beforeLength: Int, afterLength: Int, flags: Int): SurroundingText? =
            if (readable) super.getSurroundingText(beforeLength, afterLength, flags) else null
        override fun getExtractedText(request: ExtractedTextRequest?, flags: Int): ExtractedText? = null
        override fun getSelectedText(flags: Int): CharSequence? = null
        override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence? = null
        override fun getTextAfterCursor(n: Int, flags: Int): CharSequence? = null
        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            attempts += text.toString()
            return text.toString() != reject && super.commitText(text, newCursorPosition)
        }
    }

    @Test fun consecutiveChoicesWithoutBackspace() {
        val h = Host()
        Fixture(h, 2).use { f ->
            f.coordinator.accept(Mixed("A"))
            f.coordinator.accept(Mixed("1"))
            f.flush()
            assertEquals("xyA1", h.editor.value)
            assertEquals(listOf("A", "1"), h.attempts)
        }
    }

    @Test fun plainKeysAndPunctuationWithoutChoices() {
        val h = Host()
        Fixture(h, 2).use { f ->
            for (action in listOf(Backspace, Text("a"), Text("7"), Text("，"), Text("。"), Text(" "), Enter)) {
                f.coordinator.accept(action)
            }
            f.flush()
            assertEquals("xa7，。 \n", h.editor.value)
            assertEquals(listOf("，", "。"), h.attempts)
        }
    }

    @Test fun mixedBurstAfterDeletePreservesEachWrite() {
        val h = Host()
        Fixture(h, 2).use { f ->
            for (action in listOf(Backspace, Text("b"), Text("8"), Text("，"), Mixed("A"), Mixed("1"), Text(" "), Enter)) {
                f.coordinator.accept(action)
            }
            f.flush()
            assertEquals("xb8，A1 \n", h.editor.value)
            assertEquals(listOf("，", "A", "1"), h.attempts)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun rejectionNeverReplaysOrDropsFollowingChoices() {
        val h = Host().apply { reject = "2" }
        Fixture(h, 2).use { f ->
            for (key in listOf("A", "2", "B")) f.coordinator.accept(Mixed(key))
            f.flush()
            assertEquals(listOf("A", "2", "B"), h.attempts)
            assertEquals("xyAB", h.editor.value)
        }
    }

    @Test fun editorOrSelectionChangeCancelsPendingBurst() {
        for (change in listOf("connection", "restart", "new", "caret", "range", "readable")) {
            val h = Host()
            val next = Host()
            Fixture(h, 2).use { f ->
                f.flush()
                f.coordinator.accept(Mixed("A"))
                f.coordinator.accept(Mixed("1"))
                f.worker.drain()
                f.ui.removeFirst()()
                assertEquals("xyA", h.editor.value)
                when (change) {
                    "connection" -> f.bound = next
                    "restart" -> f.start(h, 3)
                    "new" -> f.start(next, 2)
                    "caret" -> f.coordinator.updateSelection(h, 3, 3, 0, 0)
                    "range" -> f.coordinator.updateSelection(h, 3, 3, 0, 1)
                    "readable" -> h.readable = true
                }
                f.flush()
                assertEquals(change, "xyA", h.editor.value)
                assertEquals(change, "xy", next.editor.value)
            }
        }
    }

    @Test fun backspaceInCompositionAndAfterSelectionStaysOrdered() {
        val h = Host()
        Fixture(h, 2).use { f ->
            f.coordinator.accept(Backspace)
            f.type("81466")
            f.coordinator.accept(Backspace)
            f.flush()
            assertEquals("x", h.editor.value)
            f.select("中国")
            f.coordinator.accept(Backspace)
            f.coordinator.accept(Mixed("A"))
            f.coordinator.accept(Mixed("1"))
            f.flush()
            assertEquals("x中A1", h.editor.value)
            assertEquals(listOf("中国", "A", "1"), h.attempts)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun compositionSpaceAndEnterSelectExactlyOnce() {
        val h = Host()
        Fixture(h, 2).use { f ->
            for (action in listOf(Text(" "), Enter)) {
                f.type("8146")
                f.coordinator.accept(action)
            }
            f.flush()
            assertEquals("xy中国中国", h.editor.value)
            assertEquals(listOf("中国", "中国"), h.attempts)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun englishCompletionWithoutVerifiablePrefixKeepsTypedLetters() {
        val h = Host()
        Fixture(h, 2).use { f ->
            f.coordinator.accept(Switch(Panels.English))
            for (ch in "hel") f.coordinator.accept(Text(ch.toString()))
            f.flush()
            f.select("hello")
            f.flush()
            assertEquals("xyhel", h.editor.value)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun rapidUnreadableEditorBurstKeepsAllSixHundredSteps() {
        val h = Host()
        Fixture(h, 2).use { f ->
            val expected = StringBuilder("xy")
            repeat(60) {
                for (action in listOf(Text("a"), Text("b"), Backspace, Text("5"), Text("，"), Mixed("C"),
                    Mixed("9"), Text(" "), Text("。"), Enter)) f.coordinator.accept(action)
                expected.append("a5，C9 。\n")
            }
            f.flush()
            assertEquals(expected.toString(), h.editor.value)
            assertEquals(240, h.attempts.size)
            assertTrue(f.rows().isEmpty())
        }
    }
}
