package org.zacard.migalaime.app

import android.text.InputFilter
import android.text.InputType
import android.text.Selection
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.TextSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Robolectric
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.Panels

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class EditorConnectionIntegrationTest {
    @Test fun backspaceSelectionCallbackDoesNotDropFollowingDigit() {
        val input = RecordingInput("ab", 2)
        Fixture(input, 2).use { f ->
            f.coordinator.accept(KeyboardAction.Backspace)
            f.type("8")
            f.worker.drain()
            f.ui.removeFirst()() // engine initialization
            f.ui.removeFirst()() // backspace applied to the editor
            assertEquals("a", input.value)
            f.coordinator.updateSelection(input, 2, 2, 1, 1)
            f.flush()
            assertEquals(listOf(8), f.state.composition.digits)
        }
    }

    @Test fun lengthFilteredEditTextCanCommitAnAlternativeThatFits() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            filters = arrayOf(InputFilter.LengthFilter(1))
            setSelection(0)
        }
        val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        Fixture(input, 0).use { f ->
            f.type("8146")
            f.flush()
            assertEquals("", edit.text.toString())
            val alternative = f.state.composition.candidates.first { it.text.length == 1 && it.text != "中" }
            f.select(alternative.text)
            f.flush()
            assertEquals(alternative.text, edit.text.toString())
            assertEquals(-1, BaseInputConnection.getComposingSpanEnd(edit.text))
            assertEquals(listOf(4, 6), f.state.composition.digits)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun lengthFilterAllowsExactCommitAndDoesNotLearnRejectionOrTruncation() {
        for ((limit, text) in listOf(0 to "", 1 to "中", 2 to "中国")) {
            val edit = focusedCheckedEditor().apply {
                inputType = InputType.TYPE_CLASS_TEXT
                filters = arrayOf(InputFilter.LengthFilter(limit))
            }
            val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
            Fixture(input, 0).use { f ->
                f.type("8146")
                f.flush()
                val baseline = f.rows()
                assertEquals("", edit.text.toString())
                f.select("中国")
                f.flush()
                assertEquals(text, edit.text.toString())
                assertFalse(f.state.composition.active)
                assertEquals(if (limit == 2) baseline + "中国\tzhong guo\t1" else baseline, f.rows())
            }
        }
    }

    @Test fun staleCommitDoesNotDeleteAnApplicationOwnedComposingRange() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("abcde")
            setSelection(5)
        }
        val real = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        // Remote IME connections may not implement takeSnapshot(). Keep the app's
        // actual EditText mutations and exercise that capability boundary.
        val input = object : InputConnectionWrapper(real, false) {
            override fun takeSnapshot(): TextSnapshot? = null
        }
        for (callbackFirst in listOf(false, true)) {
            edit.setText("abcde")
            edit.setSelection(5)
            Fixture(input, 5).use { f ->
                f.type("8146")
                f.flush()
                assertEquals("abcde", edit.text.toString())
                edit.setText("abcdefgh")
                edit.setSelection(5)
                assertTrue(real.setComposingRegion(1, 3))
                f.select("中国")
                f.worker.drain()
                if (callbackFirst) f.coordinator.updateSelection(input, 5, 5, 5, 5)
                f.flush()
                if (!callbackFirst) f.coordinator.updateSelection(input, 5, 5, 5, 5)
                f.start(RecordingInput("next", 4), 4)
                f.flush()
                assertEquals("abcdefgh", edit.text.toString())
                assertEquals(5, edit.selectionStart)
                assertEquals(1, BaseInputConnection.getComposingSpanStart(edit.text))
                assertEquals(3, BaseInputConnection.getComposingSpanEnd(edit.text))
                assertFalse(f.state.composition.active)
                assertTrue(f.rows().isEmpty())
            }
        }
    }

    @Test fun explicitCommitPreservesCharactersInUnreportedSpan() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("abcdef")
            setSelection(5)
        }
        val real = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        Fixture(real, 5).use { f ->
            f.type("8146")
            f.flush()
            assertTrue(real.setComposingRegion(1, 3))
            f.select("中国")
            f.flush()
            assertEquals("abcde中国f", edit.text.toString())
            assertEquals(-1, BaseInputConnection.getComposingSpanStart(edit.text))
            assertEquals(-1, BaseInputConnection.getComposingSpanEnd(edit.text))
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun delayedBackspaceCallbackAfterNewPreeditKeepsNativeState() {
        val input = RecordingInput("ab", 2)
        Fixture(input, 2).use { f ->
            f.coordinator.accept(KeyboardAction.Backspace)
            f.type("8")
            f.flush()
            assertEquals(listOf(8), f.state.composition.digits)
            f.coordinator.updateSelection(input, 2, 2, 1, 1)
            f.flush()
            assertEquals(listOf(8), f.state.composition.digits)
        }
    }

    @Test fun editTextBackspaceCallbackKeepsNextDigitAndExternalMoveStillCancels() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("abcd")
            setSelection(4)
        }
        val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        Fixture(input, 4).use { f ->
            repeat(2) { f.coordinator.accept(KeyboardAction.Backspace) }
            f.type("8")
            f.worker.drain()
            repeat(3) { f.ui.removeFirst()() }
            assertEquals("ab", edit.text.toString())
            f.coordinator.updateSelection(input, 4, 4, 2, 2)
            f.flush()
            assertEquals(listOf(8), f.state.composition.digits)

            edit.setSelection(1)
            f.coordinator.updateSelection(input, 2, 2, 1, 1)
            f.flush()
            assertEquals("ab", edit.text.toString())
            assertEquals(1, edit.selectionStart)
            assertFalse(f.state.composition.active)
        }
    }

    @Test fun repeatedBackspaceAndCoalescedCallbacksKeepFollowingDigit() {
        for (callbackFirst in listOf(false, true)) {
            val input = RecordingInput("abc😀", 5)
            Fixture(input, 5).use { f ->
                repeat(3) { f.coordinator.accept(KeyboardAction.Backspace) }
                f.type("8")
                f.worker.drain()
                repeat(4) { f.ui.removeFirst()() } // initialization and three repeat events
                assertEquals("a", input.value)
                if (!callbackFirst) f.flush()
                f.coordinator.updateSelection(input, 5, 5, 1, 1)
                f.coordinator.updateSelection(input, 5, 5, 3, 3)
                f.flush()
                assertEquals(listOf(8), f.state.composition.digits)
            }
        }
    }

    @Test fun selectedTextDeletionCallbackKeepsFollowingDigit() {
        for (callbackFirst in listOf(false, true)) {
            val input = RecordingInput("a😀b", 3, 1)
            Fixture(input, 3, 1).use { f ->
                f.coordinator.accept(KeyboardAction.Backspace)
                f.type("8")
                f.worker.drain()
                repeat(2) { f.ui.removeFirst()() }
                if (!callbackFirst) f.flush()
                f.coordinator.updateSelection(input, 3, 1, 1, 1)
                f.flush()
                assertEquals("ab", input.value)
                assertEquals(listOf(8), f.state.composition.digits)
            }
        }
    }

    @Test fun directEnglishCallbackDoesNotDropChineseDigitAfterPanelSwitch() {
        val input = RecordingInput("ab", 2)
        Fixture(input, 2).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            f.coordinator.accept(KeyboardAction.Text("x"))
            f.coordinator.accept(KeyboardAction.Switch(Panels.Chinese))
            f.type("8")
            f.worker.drain()
            repeat(3) { f.ui.removeFirst()() } // initialization, switch, and English text
            f.coordinator.updateSelection(input, 2, 2, 3, 3)
            f.flush()
            assertEquals("abx", input.value)
            assertEquals(listOf(8), f.state.composition.digits)
        }
    }

    @Test fun editTextMovesCaretAndCancelsNativePreedit() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("abc")
            setSelection(3)
        }
        val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        Fixture(input, 3).use { f ->
            f.type("8146")
            f.flush()
            assertEquals("abc", edit.text.toString())
            edit.setSelection(1)
            f.coordinator.updateSelection(input, 3, 3, 1, 1)
            f.flush()
            assertEquals("abc", edit.text.toString())
            assertEquals(1, Selection.getSelectionStart(edit.text))
            assertFalse(f.state.composition.active)
            assertEquals(emptyList<String>(), f.rows())
        }
    }

    @Test fun editTextAcceptsCandidateAndLearns() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("abc")
            setSelection(3)
        }
        val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        Fixture(input, 3).use { f ->
            f.type("8146")
            f.flush()
            f.select("中国")
            f.flush()
            assertEquals("abc中国", edit.text.toString())
            assertEquals(-1, BaseInputConnection.getComposingSpanEnd(edit.text))
            assertEquals(listOf("中国\tzhong guo\t1"), f.rows())
        }
    }

    @Test fun unconfirmedFirstSegmentCannotTeachWholePhrase() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.type("8146")
            f.flush()
            input.rejectReads = true
            f.select("中")
            f.flush()
            input.rejectReads = false
            f.select("国")
            f.flush()
            assertEquals("中国", input.value)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun punctuationSelectsThroughEngineAndNoLearningFlagWins() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            for (flag in listOf(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING, 0)) {
                val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT; imeOptions = flag }
                f.coordinator.start(EditorActionBridge({ input }, EditorRoute.from(info), input.start, input.end))
                f.type("8146")
                f.flush()
                val top = f.state.composition.candidates.first()
                val before = input.value
                f.coordinator.accept(KeyboardAction.Text("，"))
                f.flush()
                assertEquals(before + top.text + "，", input.value)
                if (flag == 0) assertEquals(listOf("${top.text}\t${top.pinyin}\t1"), f.rows())
                else assertTrue(f.rows().isEmpty())
            }
        }
    }

    @Test fun dictationSegmentsNeverLearnAndPrivateEditorRefusesVoice() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            val first = f.coordinator.commitDictation("中文 Hello。")
            f.coordinator.commitDictation("World!", checkNotNull(first))
            f.flush()
            assertEquals("中文 Hello World", input.value)
            assertTrue(f.rows().isEmpty())
            val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD }
            input.rejectReads = true
            f.coordinator.start(EditorActionBridge({ input }, EditorRoute.from(info), input.start, input.end))
            assertFalse(f.coordinator.permitsVoice())
            assertEquals(null, f.coordinator.commitDictation("不应上屏"))
            f.flush()
            assertEquals("中文 Hello World", input.value)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun rapidMixedOperationsPreserveTextAndLearning() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            val expected = StringBuilder()
            repeat(60) {
                f.type("8146")
                f.flush()
                f.select("中国")
                f.coordinator.accept(KeyboardAction.Text("，"))
                f.coordinator.accept(KeyboardAction.Switch(Panels.English))
                f.coordinator.accept(KeyboardAction.Text("a"))
                f.coordinator.accept(KeyboardAction.Text("b"))
                f.coordinator.accept(KeyboardAction.Backspace)
                f.coordinator.accept(KeyboardAction.Switch(Panels.Chinese))
                f.flush()
                expected.append("中国，a")
                assertEquals(expected.toString(), input.value)
            }
            assertEquals(listOf("中国\tzhong guo\t60"), f.rows())
        }
    }

    @Test fun correctionFilteredToEmptyRestoresOriginalPrefix() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("Say teh!")
            setSelection(7)
            filters = arrayOf(InputFilter { source, _, _, _, _, _ -> if (source.toString() == "the") "" else null })
        }
        val input = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        val bridge = EditorActionBridge({ input }, EditorRoute.from(EditorInfo()), 7, 7)
        var learns = 0
        bridge.replaceEnglishPrefix("teh", "the") { learns++ }
        assertEquals("Say teh!", edit.text.toString())
        assertEquals(7, edit.selectionStart)
        assertEquals(0, learns)
    }

    @Test fun allLayoutsUseVisibleTopForSpacePunctuationAndNonLiteralEnter() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            for ((mode, keys) in listOf(
                ChineseInputMode.T9Shuangpin to "8146", ChineseInputMode.T9Quanpin to "94664486",
                ChineseInputMode.FourteenXiaohe to "ZAGO", ChineseInputMode.FourteenQuanpin to "BUGAO",
                ChineseInputMode.Xiaohe to "vsgo", ChineseInputMode.QwertyQuanpin to "zhongguo",
            )) {
                f.coordinator.settings(KeyboardSettings(chineseMode = mode))
                for (action in listOf(KeyboardAction.Text(" "), KeyboardAction.Text("。"), KeyboardAction.Enter)) {
                    val before = input.value
                    for (key in keys) {
                        if (key.isDigit()) f.coordinator.accept(KeyboardAction.Digit(key.digitToInt()))
                        else f.coordinator.accept(KeyboardAction.Pinyin(key))
                    }
                    f.flush()
                    val top = f.state.composition.candidates.first()
                    val expected = when {
                        action == KeyboardAction.Enter && mode == ChineseInputMode.QwertyQuanpin -> keys
                        action == KeyboardAction.Text("。") -> top.text + "。"
                        else -> top.text
                    }
                    f.coordinator.accept(action)
                    f.flush()
                    assertEquals("$mode $action", before + expected, input.value)
                    assertFalse(f.state.composition.active)
                }
            }
        }
    }

    @Test fun englishCompletionCannotFollowCaretToIdenticalPrefix() {
        val input = RecordingInput("hel ", 4)
        Fixture(input, 4).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            "hel".forEach { f.coordinator.accept(KeyboardAction.Text(it.toString())) }
            f.flush()
            f.select("hello")
            f.worker.drain()
            input.setSelection(3, 3)
            f.flush()
            assertEquals("hel hel", input.value)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun staleEnglishChoiceCannotReplaceLongerPrefix() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            "hel".forEach { f.coordinator.accept(KeyboardAction.Text(it.toString())) }
            f.flush()
            f.coordinator.accept(KeyboardAction.Text("p"))
            f.select("hello")
            f.flush()
            assertEquals("help", input.value)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun englishCandidateFailureDoesNotErasePrefixOrLearn() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            for (ignore in listOf(false, true)) {
                "hel".forEach { f.coordinator.accept(KeyboardAction.Text(it.toString())) }
                f.flush()
                val before = input.value
                input.acceptCommit = ignore
                input.ignoreCommit = ignore
                f.select("hello")
                f.flush()
                assertEquals(before, input.value)
                assertTrue(f.rows().isEmpty())
                input.acceptCommit = true
                input.ignoreCommit = false
                f.coordinator.accept(KeyboardAction.Text(" "))
            }
        }
    }

    @Test fun addressEditorsKeepFirstLetterInTextAndCompletion() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            for (variation in listOf(InputType.TYPE_TEXT_VARIATION_URI, InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS,
                    InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS)) {
                input.value = ""
                input.setSelection(0, 0)
                val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT or variation }
                f.coordinator.start(EditorActionBridge({ input }, EditorRoute.from(info), 0, 0))
                "hel".forEach { f.coordinator.accept(KeyboardAction.Text(it.toString())) }
                f.flush()
                assertEquals("hel", input.value)
                assertEquals("hel", f.state.composition.preedit)
                f.select("hello")
                f.flush()
                assertEquals("hello", input.value)
            }
        }
    }

    @Test fun fullPinyinEnterRetainsTypedCaseAcrossBoundaryAndBackspace() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.coordinator.settings(KeyboardSettings(
                chineseMode = ChineseInputMode.QwertyQuanpin))
            for (letters in listOf("WiFi", "wifi", "Wi'Fi", "iPhone", "Orca", "W")) {
                val before = input.value
                (letters + "z").forEach { f.coordinator.accept(KeyboardAction.Pinyin(it)) }
                f.coordinator.accept(KeyboardAction.Backspace)
                f.coordinator.accept(KeyboardAction.Enter)
                f.flush()
                assertEquals(before + letters.replace("'", ""), input.value)
            }
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun addressBackspaceProbeKeepsPrefixBeforeNextLetter() {
        val input = RecordingInput("hell", 4)
        Fixture(input, 4).use { f ->
            val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI }
            f.coordinator.start(EditorActionBridge({ input }, EditorRoute.from(info), 4, 4))
            f.coordinator.accept(KeyboardAction.Backspace)
            f.flush()
            assertEquals("hel", f.state.composition.preedit)
            f.coordinator.accept(KeyboardAction.Text("l"))
            f.flush()
            assertEquals("hell", f.state.composition.preedit)
            assertEquals("hell", input.value)
        }
    }

    @Test fun fullPinyinEnterWritesRawLettersAndNoLearning() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.coordinator.settings(KeyboardSettings(
                chineseMode = ChineseInputMode.QwertyQuanpin))
            "nihao".forEach { f.coordinator.accept(KeyboardAction.Pinyin(it)) }
            f.flush()
            assertEquals("你好", f.state.composition.candidates.first().text)
            f.coordinator.accept(KeyboardAction.Enter)
            f.flush()
            assertEquals("nihao", input.value)
            assertFalse(f.state.composition.active)
            assertTrue(f.rows().isEmpty())
        }
    }

    @Test fun noCandidateNeverLeaksKeyCodesThroughNativeEngine() {
        val input = RecordingInput()
        Fixture(input, 0).use { f ->
            f.type("63")
            f.flush()
            assertTrue(f.state.composition.candidates.isNotEmpty())
            // Blocking the visible page can reveal more low-frequency characters.
            repeat(8) {
                for (candidate in f.state.composition.candidates) f.coordinator.accept(KeyboardAction.Block(candidate))
                f.flush()
            }
            assertTrue(f.state.composition.active)
            assertTrue(f.state.composition.candidates.isEmpty())
            f.coordinator.accept(KeyboardAction.Text(" "))
            f.flush()
            assertEquals("", input.value)
            assertFalse(f.state.composition.active)
        }
    }

    @Test fun englishTypingSuggestionsBatchReplaceLearningAndPasswordBypass() {
        val edit = focusedCheckedEditor().apply {
            inputType = InputType.TYPE_CLASS_TEXT
            setText("")
            setSelection(0)
        }
        val rawInput = checkNotNull(edit.onCreateInputConnection(EditorInfo()))
        val input = object : InputConnectionWrapper(rawInput, false) {
            override fun sendKeyEvent(event: android.view.KeyEvent): Boolean = edit.dispatchKeyEvent(event)
        }
        Fixture(input, 0).use { f ->
            f.coordinator.accept(KeyboardAction.Switch(Panels.English))
            for (ch in "dont") f.coordinator.accept(KeyboardAction.Text(ch.toString()))
            f.flush()
            assertEquals("dont", edit.text.toString())
            assertEquals("dont", f.state.composition.candidates.first().text)
            assertEquals("don't", f.state.composition.candidates[1].text)

            // Tap contraction candidate -> batch edit replaces "dont" with "don't" without duplication and learns @en
            f.select("don't")
            f.flush()
            assertEquals("don't", edit.text.toString())
            assertFalse(f.state.composition.active)
            assertTrue(f.rows().contains("don't\t@en\t1"))

            // Space + prefix "hel" -> inline text + completions ("hello", "help", "health"); Backspace updates prefix to "he"
            f.coordinator.accept(KeyboardAction.Text(" "))
            for (ch in "hel") f.coordinator.accept(KeyboardAction.Text(ch.toString()))
            f.flush()
            assertEquals("don't hel", edit.text.toString())
            assertTrue(f.state.composition.candidates.any { it.text == "hello" })
            assertTrue(f.state.composition.candidates.any { it.text == "health" && it.corrected })
            f.coordinator.accept(KeyboardAction.Backspace)
            f.flush()
            assertEquals("don't he", edit.text.toString())
            assertEquals("he", f.state.composition.preedit)

            // Punctuation keeps exact typed letters without forced auto-corrupt
            for (ch in "lp.") f.coordinator.accept(KeyboardAction.Text(ch.toString()))
            f.flush()
            assertEquals("don't help.", edit.text.toString())
            assertFalse(f.state.composition.active)

            // Fuzzy transposition "Teh" -> Title-case "The"
            f.coordinator.accept(KeyboardAction.Text(" "))
            for (ch in "Teh") f.coordinator.accept(KeyboardAction.Text(ch.toString()))
            f.flush()
            assertEquals("The", f.state.composition.candidates[1].text)
            f.select("The")
            f.flush()
            assertEquals("don't help. The", edit.text.toString())

            // Password field strictly bypasses all English candidate suggestions and learning
            val rowsBeforePw = f.rows()
            val pwInput = RecordingInput().apply { rejectReads = true }
            val pwInfo = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD }
            f.coordinator.start(EditorActionBridge({ pwInput }, EditorRoute.from(pwInfo), 0, 0))
            for (ch in "dont") f.coordinator.accept(KeyboardAction.Text(ch.toString()))
            f.flush()
            assertEquals("dont", pwInput.value)
            assertFalse(f.state.composition.active)
            assertTrue(f.state.composition.candidates.isEmpty())
            assertEquals(rowsBeforePw, f.rows())
        }
    }

    internal class Fixture(input: InputConnection, cursor: Int, end: Int = cursor) : AutoCloseable {
        private val context = RuntimeEnvironment.getApplication()
        val worker = ManualExecutor()
        val ui = ArrayDeque<() -> Unit>()
        var state = KeyboardUiState()
        var bound = input
        var rejectedCandidates = 0
        var blockedCommits = 0
        var caretRequired = 0
        var editorComposing = 0
        var contextChanged = 0
        val coordinator = InputSessionCoordinator({ NativeSessionEngine.open(context) }, worker, { ui.addLast(it) },
            { _, next -> state = next }, {}, { error("Unexpected engine error") }, { rejectedCandidates++ },
            { blockedCommits++ }, { caretRequired++ }, { editorComposing++ }, { contextChanged++ })

        init { start(input, cursor, end) }

        fun start(input: InputConnection, cursor: Int, end: Int = cursor) {
            bound = input
            val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }
            coordinator.start(EditorActionBridge({ bound }, EditorRoute.from(info), cursor, end))
        }

        fun type(digits: String) {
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

        fun flush() {
            do {
                worker.drain()
                while (ui.isNotEmpty()) ui.removeFirst()()
            } while (worker.pending)
        }

        override fun close() {
            coordinator.close()
            flush()
        }
    }
}

internal fun focusedCheckedEditor(): CheckedInsertionEditText {
    val activity = Robolectric.buildActivity(android.app.Activity::class.java).setup().get()
    return CheckedInsertionEditText(activity).also {
        activity.setContentView(it)
        check(it.requestFocus())
    }
}
