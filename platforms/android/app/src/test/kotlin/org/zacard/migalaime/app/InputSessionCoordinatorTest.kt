package org.zacard.migalaime.app

import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.PinyinChoice
import java.util.concurrent.AbstractExecutorService
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class InputSessionCoordinatorTest {
    @Test fun passwordTypingBypassesEnginePreeditLearningAndVoice() {
        val text = InputType.TYPE_CLASS_TEXT
        val privateEditors = listOf(
            (text or InputType.TYPE_TEXT_VARIATION_PASSWORD) to 0,
            (text or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD) to 0,
            (text or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD) to 0,
            (InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD) to 0,
        )
        for ((inputType, options) in privateEditors) {
            val fixture = Fixture()
            fixture.start(inputType, options)
            fixture.coordinator.accept(KeyboardAction.Switch(Panels.Chinese))
            fixture.coordinator.accept(KeyboardAction.Return)
            fixture.coordinator.accept(KeyboardAction.Digit(8))
            fixture.coordinator.accept(KeyboardAction.Select(0, prefix))
            fixture.coordinator.accept(KeyboardAction.Pin(prefix))
            fixture.coordinator.accept(KeyboardAction.Block(prefix))
            fixture.coordinator.accept(KeyboardAction.Voice)
            fixture.coordinator.accept(KeyboardAction.Text("x7!"))
            fixture.flush()
            assertEquals("x7!", fixture.input.value)
            assertTrue(fixture.input.composing.isEmpty())
            assertEquals(0, fixture.opens)
            assertEquals(0, fixture.voiceCalls)
            assertFalse(fixture.state.allowChinese)
            assertTrue(fixture.state.privateInput)
            assertEquals(1, fixture.panels.size)
        }
    }

    @Test fun switchingRestoresPreviousPanelsAndSettingsStayLive() {
        val fixture = Fixture()
        fixture.start()
        fixture.coordinator.accept(KeyboardAction.Switch(Panels.English))
        fixture.coordinator.accept(KeyboardAction.Switch(Panels.Number))
        fixture.coordinator.accept(KeyboardAction.Switch(Panels.Symbols))
        fixture.coordinator.accept(KeyboardAction.Return)
        fixture.coordinator.accept(KeyboardAction.Return)
        fixture.coordinator.accept(KeyboardAction.Switch(Panels.Chinese))
        fixture.coordinator.settings(KeyboardSettings(showKeyHints = false, heightPercent = 115))
        assertEquals(listOf(Panels.Chinese, Panels.English, Panels.Number, Panels.Symbols, Panels.Number, Panels.English, Panels.Chinese, Panels.Chinese), fixture.panels)
        assertFalse(fixture.state.settings.showKeyHints)
        assertEquals(115, fixture.state.settings.heightPercent)
    }

    @Test fun automaticNumericPanelCanReturnToDirectEnglishInput() {
        val fixture = Fixture()
        fixture.start(InputType.TYPE_CLASS_NUMBER)
        fixture.coordinator.accept(KeyboardAction.Return)
        fixture.coordinator.accept(KeyboardAction.Text("x"))
        fixture.coordinator.accept(KeyboardAction.Switch(Panels.Chinese))
        fixture.flush()
        assertEquals(listOf(Panels.Number, Panels.English), fixture.panels)
        assertEquals("x", fixture.input.value)
        assertEquals(0, fixture.opens)
    }

    @Test fun nativeSnapshotPreservesPartialCommitCandidateLayersAndPinState() {
        val snapshot = NativeSessionEngine.parseSnapshot(
            """{
                "preedit":"66", "digits":[6,6], "locks":[[0,"mo"]], "action":"Commit", "has_explicit_syllable_edit":true,
                "committed_text":"周", "completed_phrase":null,
                "candidates":[{"text":"末","pinyin":"mo","kind":"Character","consumed_syllables":1,"consumed_units":2,"pinned":true}],
                "pinyin_candidates":[{"slot":0,"spelling":"mo","score":null}]
            }""".trimIndent(),
        )
        assertEquals("周", snapshot.committed)
        assertEquals("66", snapshot.composition.preedit)
        assertEquals(mapOf(0 to "mo"), snapshot.composition.locks)
        assertTrue(snapshot.composition.hasExplicitSyllableEdit)
        assertEquals(listOf(PinyinChoice(0, "mo")), snapshot.composition.pinyinChoices)
        assertEquals(listOf(tail.copy(pinned = true, consumedUnits = 2, nativeIndex = 0)), snapshot.composition.candidates)
    }

    @Test fun progressiveCommitOnlyInsertsEachSegmentOnce() {
        val fixture = Fixture()
        fixture.start()
        fixture.coordinator.accept(KeyboardAction.Digit(8))
        fixture.flush()
        assertEquals("", fixture.input.value)
        fixture.coordinator.accept(KeyboardAction.Select(1, prefix))
        fixture.flush()
        assertEquals("周", fixture.input.value)
        assertEquals(listOf(6, 6), fixture.state.composition.digits)
        fixture.coordinator.accept(KeyboardAction.Enter)
        fixture.flush()
        assertEquals("周末", fixture.input.value)
        assertFalse(fixture.state.composition.active)
        assertEquals(listOf(1, 0), fixture.engine.selections)
        assertTrue(fixture.input.actions.isEmpty())
    }

    @Test fun abandonedEditorCannotReceiveQueuedActionsOrUseEngineInPasswordField() {
        val fixture = Fixture()
        fixture.start()
        fixture.coordinator.accept(KeyboardAction.Digit(8))
        fixture.worker.drain()
        val abandoned = fixture.input
        fixture.start(InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        fixture.coordinator.accept(KeyboardAction.Text("secret"))
        fixture.flush()
        assertTrue(abandoned.composing.isEmpty())
        assertEquals("secret", fixture.input.value)
        assertTrue(fixture.input.composing.isEmpty())
        assertEquals(1, fixture.opens)
        assertEquals(1, fixture.engine.keyCalls)
    }

    @Test fun clearDeletesPreeditAndCloseReleasesNativeEngineOnce() {
        val fixture = Fixture()
        fixture.start()
        fixture.coordinator.accept(KeyboardAction.Digit(8))
        fixture.flush()
        fixture.coordinator.accept(KeyboardAction.Clear)
        fixture.flush()
        assertEquals("", fixture.input.value)
        fixture.coordinator.close()
        fixture.coordinator.close()
        fixture.flush()
        assertEquals(1, fixture.engine.closes)
    }

    private class Fixture {
        val engine = FakeEngine()
        val worker = ManualExecutor()
        private val ui = ArrayDeque<() -> Unit>()
        val panels = mutableListOf<String>()
        var opens = 0
        var voiceCalls = 0
        var state = KeyboardUiState()
        var input = RecordingInput()
        val coordinator = InputSessionCoordinator({ opens++; engine }, worker, { ui.addLast(it) },
            { panel, next -> panels += panel; state = next }, { voiceCalls++ }, { error("Unexpected engine error") })

        fun start(type: Int = InputType.TYPE_CLASS_TEXT, options: Int = 0) {
            val next = RecordingInput()
            input = next
            val info = EditorInfo().apply { inputType = type; imeOptions = EditorInfo.IME_ACTION_SEARCH or options }
            coordinator.start(EditorActionBridge({ next }, EditorRoute.from(info), 0, 0))
        }

        fun flush() {
            worker.drain()
            while (ui.isNotEmpty()) ui.removeFirst()()
        }
    }

    private class FakeEngine : SessionEngine {
        var current = EngineSnapshot()
        var keyCalls = 0
        var closes = 0
        val selections = mutableListOf<Int>()
        private var saved: EngineSnapshot? = null
        override fun checkpoint() { saved = current }
        override fun settle(keep: Boolean) {
            if (!keep) current = checkNotNull(saved)
            saved = null
        }
        override fun key(digit: Int) {
            keyCalls++
            current = EngineSnapshot(Composition("8166", listOf(8, 1, 6, 6), candidates = listOf(whole, prefix)))
        }
        override fun select(index: Int) {
            selections += index
            current = if (index == 1) EngineSnapshot(Composition("66", listOf(6, 6), candidates = listOf(tail)), "周")
            else EngineSnapshot(committed = current.composition.candidates[index].text)
        }
        override fun snapshot() = current
        override fun learn(phrase: ConfirmedPhrase) = Unit
        override fun backspace() = clear()
        override fun clear() { current = EngineSnapshot() }
        override fun lock(choice: PinyinChoice) = Unit
        override fun pin(candidate: Candidate) = Unit
        override fun block(candidate: Candidate) = Unit
        override fun close() { closes++ }
    }

    companion object {
        private val whole = Candidate("周末", "zhou mo", CandidateKind.WholeSentence, 2)
        private val prefix = Candidate("周", "zhou", CandidateKind.Character, 1)
        private val tail = Candidate("末", "mo", CandidateKind.Character, 1)
    }
}

internal class ManualExecutor : AbstractExecutorService() {
    private val queue = ArrayDeque<Runnable>()
    private var closed = false
    val pending get() = queue.isNotEmpty()
    override fun execute(command: Runnable) { check(!closed); queue += command }
    override fun shutdown() { closed = true }
    override fun shutdownNow() = queue.toMutableList().also { queue.clear(); shutdown() }
    override fun isShutdown() = closed
    override fun isTerminated() = closed && queue.isEmpty()
    override fun awaitTermination(timeout: Long, unit: TimeUnit) = isTerminated
    fun drain() { while (queue.isNotEmpty()) queue.removeFirst().run() }
}
