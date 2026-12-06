package org.zacard.migalaime.app

import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.MigalaNative

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class EditorLearningIntegrationTest {
    @Test fun focusChangeDropsQueuedSelectionAndNativeResultWithoutLearning() {
        for (runNative in listOf(false, true)) Fixture().use { f ->
            f.type("8146")
            val old = f.input
            f.select("中国")
            if (runNative) f.worker.drain()
            assertEquals(emptyList<String>(), f.rows())
            f.start(RecordingInput().apply { rejectReads = true }, InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
            f.coordinator.updateSelection(old, 2, 2, 0, 0)
            f.coordinator.accept(KeyboardAction.Text("test7"))
            f.flush()
            assertEquals("", old.value)
            assertEquals("test7", f.input.value)
            assertTrue(f.input.composing.isEmpty())
            assertEquals(emptyList<String>(), f.rows())
        }
    }

    @Test fun rejectedIgnoredAndThrowingCommitsLeaveDictionaryUntouched() {
        for (failure in listOf("rejected", "ignored", "exception")) Fixture().use { f ->
            f.type("8146")
            f.input.acceptCommit = failure != "rejected"
            f.input.ignoreCommit = failure == "ignored"
            f.input.throwOnCommit = failure == "exception"
            f.select("中国")
            f.flush()
            assertEquals("", f.input.value)
            assertEquals(failure == "rejected", f.state.composition.active)
            assertEquals(emptyList<String>(), f.rows())
        }
    }

    @Test fun selectedPhraseLearnsExactlyOnceEvenIfFocusChangesBeforeDiskWrite() = Fixture().use { f ->
        f.type("8146")
        f.select("中国")
        f.worker.drain()
        assertEquals(emptyList<String>(), f.rows())
        f.drainUi()
        val old = f.input
        assertEquals("中国", old.value)
        f.start(RecordingInput(), InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        f.flush()
        assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
    }

    @Test fun spaceAcceptsDefaultButExplicitCorrectionStillWins() = Fixture().use { f ->
        repeat(20) {
            f.start(RecordingInput())
            f.type("4694")
            f.coordinator.accept(KeyboardAction.Text(" "))
            f.flush()
            assertEquals("回忆", f.input.value)
        }
        assertEquals(listOf("回忆\thui yi\t1"), f.rows())
        f.start(RecordingInput())
        f.type("4694")
        f.select("会议")
        f.flush()
        assertEquals("会议", f.input.value)
        assertTrue(f.rows().contains("会议\thui yi\t8"))
        f.start(RecordingInput())
        f.type("4694")
        assertEquals("会议", f.state.composition.candidates.first().text)
    }

    @Test fun missingLearningIntentRecordsOnlyDefaultWeight() = Fixture().use { f ->
        val snapshot = NativeSessionEngine.parseSnapshot(
            """{
                "preedit":"", "digits":[], "locks":[], "candidates":[], "pinyin_candidates":[],
                "committed_text":"回忆", "action":"Commit", "completed_phrase":"回忆", "deferred_reading":"hui yi"
            }""",
        )
        val phrase = checkNotNull(snapshot.learning)
        assertFalse(ConfirmedPhrase("回忆", "hui yi").correction)
        assertFalse(phrase.correction)
        NativeSessionEngine.open(RuntimeEnvironment.getApplication()).use { engine -> engine.learn(phrase) }
        assertEquals(listOf("回忆\thui yi\t1"), f.rows())
    }

    @Test fun queuedSameCodeUsesLearningFromTheConfirmedCommit() = Fixture().use { f ->
        f.type("4694")
        assertEquals("回忆", f.state.composition.candidates.first().text)
        f.select("会议")
        f.queueDigits("4694")
        f.worker.drain() // Native selection completed; the UI has not accepted the commit.
        assertEquals("", f.input.value)
        assertEquals(emptyList<String>(), f.rows())

        f.flush()
        assertEquals("会议", f.input.value)
        assertEquals(listOf("会议\thui yi\t8"), f.rows())
        assertEquals(listOf(4, 6, 9, 4), f.state.composition.digits)
        val top = f.state.composition.candidates.first()
        assertEquals("会议", top.text)
        assertTrue(top.userBoosted)
    }

    @Test fun partialSelectionThenZeroTapCommitsAndLearnsFullPhrase() = Fixture().use { f ->
        f.type("8146")
        f.select("中")
        f.flush()
        assertEquals(emptyList<String>(), f.rows())
        assertEquals(listOf(4, 6), f.state.composition.digits)
        val tail = f.state.composition.candidates.first().text
        f.type("0")
        assertEquals("中$tail", f.input.value)
        assertEquals(1, f.rows().size)
        assertEquals("中$tail", f.rows().single().substringBefore('\t'))
    }

    @Test fun failedPartialCommitDropsAlreadyQueuedTail() = Fixture().use { f ->
        f.type("8146")
        f.input.acceptCommit = false
        f.select("中")
        f.coordinator.accept(KeyboardAction.Digit(0))
        f.flush()
        assertEquals("", f.input.value)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun unchangedCallbackKeepsPreeditAndRealCaretMoveClearsIt() = Fixture().use { f ->
        f.start(RecordingInput("abc", 3))
        f.type("8")
        f.type("146")
        f.coordinator.updateSelection(f.input, 3, 3, 3, 3)
        assertTrue(f.state.composition.active)
        f.input.setSelection(1, 1)
        f.coordinator.updateSelection(f.input, 3, 3, 1, 1)
        f.flush()
        assertEquals("abc", f.input.value)
        assertEquals(1, f.input.start)
        assertFalse(f.state.composition.active)
    }

    @Test fun changedFocusBeforeSelectionCallbackCannotWriteToEitherEditor() = Fixture().use { f ->
        f.type("8146")
        f.select("中国")
        f.worker.drain()
        val old = f.input
        val next = RecordingInput("other", 5)
        f.bound = next
        f.drainUi()
        assertEquals("", old.value)
        assertEquals("other", next.value)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun removedSpanPreservesEditorTextAndDiscardsNativeSelection() = Fixture().use { f ->
        f.type("8146")
        f.select("中国")
        f.worker.drain()
        f.input.finishComposingText()
        f.input.value = "application edit"
        f.input.setSelection(5, 5)
        f.coordinator.updateSelection(f.input, 2, 2, 5, 5)
        f.flush()
        assertEquals("application edit", f.input.value)
        assertEquals(5, f.input.start)
        assertFalse(f.state.composition.active)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun sameCaretExternalTextReplacementBlocksTheStaleCandidate() = Fixture().use { f ->
        f.start(RecordingInput("甲乙", 2))
        f.type("8146")
        f.input.value = "中国"
        f.select("中国")
        f.flush()
        assertEquals("中国", f.input.value)
        assertTrue(f.state.composition.active)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun spanRemovalAtSameCaretKeepsEditorAcceptedTextAcrossNextFocus() = Fixture().use { f ->
        f.start(RecordingInput("中国", 2))
        f.type("8146")
        val old = f.input
        f.coordinator.updateSelection(old, 2, 2, 2, 2)
        assertTrue(f.state.composition.active)
        f.coordinator.updateSelection(old, 2, 2, 2, 2)
        f.flush()
        assertTrue(f.state.composition.active)
        f.start(RecordingInput("other", 5))
        f.flush()
        assertEquals("中国", old.value)
        assertEquals("other", f.input.value)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun editorsWithUnavailableReadbackRetainCandidatesWithoutLearning() = Fixture().use { f ->
        f.type("8146")
        f.input.extracts = false
        f.select("中国")
        f.flush()
        assertEquals("", f.input.value)
        assertTrue(f.state.composition.active)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun applicationRestartPreservesReplacedTextAndDiscardsPendingResult() = Fixture().use { f ->
        f.type("8146")
        f.select("中国")
        f.worker.drain()
        f.input.finishComposingText()
        f.input.value = "replacement"
        f.input.setSelection(4, 4)
        f.coordinator.finish()
        f.start(f.input)
        f.flush()
        assertEquals("replacement", f.input.value)
        assertFalse(f.state.composition.active)
        assertEquals(emptyList<String>(), f.rows())
    }

    @Test fun restartOnSameConnectionDiscardsOnlyKeyboardPreedit() = Fixture().use { f ->
        f.start(RecordingInput("abc", 3))
        f.type("8146")
        f.coordinator.finish()
        f.start(f.input)
        f.flush()
        assertEquals("abc", f.input.value)
        assertFalse(f.state.composition.active)
    }

    @Test fun externalSelectionRetiresStaleCompositionAndFreshCommitReplacesSelection() = Fixture().use { f ->
        f.start(RecordingInput("ab😀cd", 2))
        f.type("8146")
        f.input.setSelection(1, 5)
        f.coordinator.updateSelection(f.input, 2, 2, 1, 5)
        f.flush()
        assertEquals("ab😀cd", f.input.value)
        assertEquals(1, f.input.start)
        assertEquals(5, f.input.end)
        assertFalse(f.state.composition.active)
        // Fresh typing and commit replaces the active selection cleanly (P0-3).
        f.type("8146")
        f.select("中国")
        f.flush()
        assertEquals("a中国d", f.input.value)
    }

    @Test fun cursorSlideCancelsCandidatesOrRawEncodingAndMovesAcrossCommittedText() {
        for (digits in listOf("8146", "28")) Fixture().use { f ->
            f.start(RecordingInput("a😀b", 4))
            f.type(digits)
            f.coordinator.accept(KeyboardAction.Cursor(-2))
            f.flush()
            assertEquals("a😀b", f.input.value)
            assertEquals(1, f.input.start)
            assertFalse(f.state.composition.active)
            assertEquals(emptyList<String>(), f.rows())
        }
    }

    private class Fixture : AutoCloseable {
        private val context = RuntimeEnvironment.getApplication()
        val worker = ManualExecutor()
        private val ui = ArrayDeque<() -> Unit>()
        var input = RecordingInput()
        var bound = input
        var state = KeyboardUiState()
        val coordinator = InputSessionCoordinator({ NativeSessionEngine.open(context) }, worker, { ui.addLast(it) },
            { _, next -> state = next }, {}, { error("Unexpected engine error") })

        init { start(input) }

        fun start(next: RecordingInput, type: Int = InputType.TYPE_CLASS_TEXT) {
            // Let the old bridge finish while the old connection is still valid.
            coordinator.finish()
            input = next
            bound = next
            val info = EditorInfo().apply { inputType = type }
            coordinator.start(EditorActionBridge({ next.takeIf { bound === next } }, EditorRoute.from(info), next.start, next.end))
        }

        fun type(digits: String) {
            queueDigits(digits)
            flush()
        }

        fun queueDigits(digits: String) {
            for (digit in digits) coordinator.accept(KeyboardAction.Digit(digit.digitToInt()))
        }

        fun select(text: String) {
            val index = state.composition.candidates.indexOfFirst { it.text == text }
            assertTrue("Missing candidate $text", index >= 0)
            coordinator.accept(KeyboardAction.Select(index, state.composition.candidates[index]))
        }

        fun rows(): List<String> {
            val dictionary = context.filesDir.resolve("sys_dict.bin").absolutePath
            val database = context.filesDir.resolve("user_dict.sqlite3").absolutePath
            return MigalaNative.open(dictionary, database).use { observer ->
                observer.exportTsv().lineSequence().filter { it.isNotBlank() && !it.startsWith('#') }
                    .map { it.split('\t').take(3).joinToString("\t") }.toList()
            }
        }

        fun drainUi() { while (ui.isNotEmpty()) ui.removeFirst()() }
        fun flush() {
            do {
                worker.drain()
                drainUi()
            } while (worker.pending)
        }

        override fun close() {
            coordinator.close()
            flush()
        }
    }
}
