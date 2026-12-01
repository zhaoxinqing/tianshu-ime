package org.zacard.migalaime.app

import android.view.inputmethod.InputConnection
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import java.io.Closeable
import java.util.concurrent.ExecutorService

/** Editor operations and panel state belong to the UI thread. The engine belongs to [worker]. */
internal class InputSessionCoordinator(
    private val engineFactory: () -> SessionEngine,
    private val worker: ExecutorService,
    private val postToUi: (() -> Unit) -> Unit,
    private val render: (String, KeyboardUiState) -> Unit,
    private val voice: () -> Unit,
    private val reportEngineError: () -> Unit,
    private val reportCandidateRejected: () -> Unit = {},
) : Closeable {
    private var editor: EditorActionBridge? = null
    private var panel = Panels.Chinese
    private val previousPanels = ArrayDeque<String>()
    private var state = KeyboardUiState()
    private var engine: SessionEngine? = null
    private var engineGeneration = -1L
    private var composition = Composition()
    private var unconfirmedSegment = false
    @Volatile private var generation = 0L
    private var closed = false

    fun start(bridge: EditorActionBridge) {
        generation++
        editor = bridge
        unconfirmedSegment = false
        panel = bridge.route.panel
        previousPanels.clear()
        state = state.copy(composition = Composition(), enterLabel = bridge.route.enterLabel,
            allowChinese = bridge.route.allowChinese, privateInput = bridge.route.privateInput)
        publish()
        if (bridge.route.allowChinese) submit { prepareEngine(it); Effect() }
    }

    fun finish() {
        val token = ++generation
        editor = null
        unconfirmedSegment = false
        state = state.copy(composition = Composition())
        publish()
        resetEngine(token)
    }

    fun settings(settings: KeyboardSettings) {
        state = state.copy(settings = settings)
        publish()
    }

    fun updateSelection(connection: InputConnection?, oldStart: Int, oldEnd: Int, start: Int, end: Int, composingStart: Int, composingEnd: Int) {
        val bridge = editor ?: return
        if (bridge.matches(connection) && bridge.selectionChanged(oldStart, oldEnd, start, end, composingStart, composingEnd)) invalidateComposition()
    }

    private fun invalidateComposition() {
        val token = ++generation
        unconfirmedSegment = false
        editor?.discardComposition()
        state = state.copy(composition = Composition())
        publish()
        resetEngine(token)
    }

    private fun resetEngine(token: Long) {
        submit {
            engine?.clear()
            engineGeneration = token
            Effect(composition = Composition())
        }
    }

    fun accept(action: KeyboardAction) {
        val bridge = editor?.takeIf { it.isCurrent() } ?: return
        when (action) {
            is KeyboardAction.Switch -> switch(action.panelId)
            KeyboardAction.Return -> {
                if (previousPanels.isNotEmpty()) {
                    panel = previousPanels.removeLast()
                    publish()
                } else if (panel == Panels.Number && !bridge.route.privateInput) {
                    panel = Panels.English
                    publish()
                }
            }
            KeyboardAction.Voice -> if (!bridge.route.privateInput) voice()
            else -> {
                if (!bridge.route.allowChinese) {
                    deliverDirect(bridge, action)
                    return
                }
                val source = panel
                submit { token ->
                    if (source != Panels.Chinese || (!composition.active &&
                            (action is KeyboardAction.Text || action is KeyboardAction.Cursor ||
                                action == KeyboardAction.Backspace || action == KeyboardAction.Enter))) {
                        return@submit Effect(direct = action)
                    }
                    ChineseAction(action, prepareEngine(token)).apply()
                }
            }
        }
    }

    private fun switch(destination: String) {
        if (destination == panel || destination !in panelIds) return
        val bridge = editor ?: return
        if (destination == Panels.Chinese && !bridge.route.allowChinese) return
        if (panel == Panels.Chinese) {
            submit { token ->
                if (!composition.active) Effect()
                else ChineseAction(KeyboardAction.Enter, prepareEngine(token)).finishComposition()
            }
        }
        if (destination == Panels.Chinese || destination == Panels.English) {
            previousPanels.clear()
        } else {
            previousPanels.addLast(panel)
        }
        panel = destination
        publish()
    }

    fun refresh() = publish()

    private fun publish() = render(panel, state)

    private fun prepareEngine(token: Long): SessionEngine {
        val value = engine ?: engineFactory().also { engine = it }
        if (engineGeneration != token) {
            value.clear()
            composition = Composition()
            engineGeneration = token
        }
        return value
    }

    private fun submit(operation: (Long) -> Effect) {
        val token = generation
        if (closed) return
        worker.execute {
            if (generation != token) return@execute
            try {
                val effect = operation(token)
                effect.composition?.let { composition = it }
                postToUi {
                    if (generation == token) editor?.takeIf { it.isCurrent() }?.let { deliver(it, effect) }
                }
            } catch (_: Exception) {
                resetAfterError(token)
            } catch (_: LinkageError) {
                resetAfterError(token)
            }
        }
    }

    private fun resetAfterError(token: Long) {
        engineGeneration = -1L
        composition = Composition()
        postToUi {
            if (generation != token) return@postToUi
            editor?.discardComposition()
            state = state.copy(composition = Composition())
            publish()
            reportEngineError()
        }
    }

    private fun deliver(bridge: EditorActionBridge, effect: Effect) {
        if (effect.commit != null) {
            val result = if (effect.candidate) bridge.commitCandidate(effect.commit)
            else EditorActionBridge.CandidateCommit(bridge.commit(effect.commit))
            if (editor !== bridge) return
            if (!result.delivered) {
                invalidateComposition()
                if (effect.candidate && bridge.isCurrent()) reportCandidateRejected()
                return
            }
            if (effect.candidate && !result.confirmed) unconfirmedSegment = true
            effect.learning?.takeUnless { unconfirmedSegment }?.let { phrase ->
                // Acceptance is final for this editor even if focus changes before the disk write.
                worker.execute {
                    try {
                        checkNotNull(engine).learn(phrase)
                    } catch (_: Exception) {
                        postToUi(reportEngineError)
                    } catch (_: LinkageError) {
                        postToUi(reportEngineError)
                    }
                }
            }
        }
        effect.composition?.let {
            if (!it.active) {
                unconfirmedSegment = false
                bridge.discardComposition()
            } else if (!state.composition.active) bridge.startComposition()
            state = state.copy(composition = it)
            publish()
        }
        effect.direct?.let { deliverDirect(bridge, it) }
    }

    private fun deliverDirect(bridge: EditorActionBridge, action: KeyboardAction) {
        when (action) {
            is KeyboardAction.Text -> bridge.commit(action.value, action.cursorInsidePair)
            is KeyboardAction.Cursor -> bridge.moveCursorBy(action.delta)
            KeyboardAction.Backspace -> bridge.backspace()
            KeyboardAction.Enter -> bridge.enter()
            else -> Unit
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        generation++
        editor = null
        worker.execute {
            engine?.close()
            engine = null
        }
        worker.shutdown()
    }

    private data class Effect(
        val composition: Composition? = null,
        val commit: String? = null,
        val direct: KeyboardAction? = null,
        val learning: ConfirmedPhrase? = null,
        val candidate: Boolean = false,
    )

    private inner class ChineseAction(private val action: KeyboardAction, private val native: SessionEngine) {
        fun apply(): Effect {
            when (val operation = action) {
                is KeyboardAction.Digit -> native.key(operation.value)
                is KeyboardAction.Select -> {
                    val index = if (composition.candidates.getOrNull(operation.index) == operation.candidate) operation.index
                    else composition.candidates.indexOfFirst { it.sameWord(operation.candidate) }
                    if (index < 0) return Effect()
                    native.select(index)
                }
                is KeyboardAction.Lock -> {
                    if (operation.choice !in composition.pinyinChoices) return Effect()
                    native.lock(operation.choice)
                }
                is KeyboardAction.Pin -> native.pin(operation.candidate)
                is KeyboardAction.Block -> native.block(operation.candidate)
                KeyboardAction.Backspace -> native.backspace()
                KeyboardAction.Clear -> native.clear()
                KeyboardAction.Enter, is KeyboardAction.Text -> {
                    val result = finishComposition()
                    return if (operation == KeyboardAction.Enter) result else result.copy(direct = operation)
                }
                is KeyboardAction.Cursor -> {
                    native.clear()
                    return Effect(composition = Composition(), direct = operation)
                }
                else -> return Effect()
            }
            val snapshot = native.snapshot()
            return Effect(snapshot.composition, if (snapshot.action == "DirectPunctuation") "，" else snapshot.committed,
                learning = snapshot.learning, candidate = snapshot.action == "Commit" || action is KeyboardAction.Select)
        }

        fun finishComposition(): Effect {
            val index = composition.candidates.indexOfFirst { it.consumedSyllables == (composition.digits.size + 1) / 2 }
            if (index >= 0) {
                native.select(index)
                val result = native.snapshot()
                return Effect(result.composition, result.committed, learning = result.learning, candidate = true)
            }
            native.clear()
            return Effect(Composition(), composition.preedit, candidate = true)
        }

        private fun Candidate.sameWord(other: Candidate) = text == other.text && pinyin == other.pinyin && consumedSyllables == other.consumedSyllables
    }

    private companion object {
        val panelIds = setOf(Panels.Chinese, Panels.English, Panels.Number, Panels.Symbols)
    }
}
