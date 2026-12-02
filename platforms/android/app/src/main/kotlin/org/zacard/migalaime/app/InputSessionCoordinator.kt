package org.zacard.migalaime.app

import android.view.inputmethod.InputConnection
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.ChineseInputMode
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
    private val reportUnsupportedCommit: () -> Unit = {},
    private val reportSelectionRequired: () -> Unit = {},
    private val reportEditorComposing: () -> Unit = {},
    private val reportContextChanged: () -> Unit = {},
) : Closeable {
    private var editor: EditorActionBridge? = null
    private var panel = Panels.Chinese
    private val previousPanels = ArrayDeque<String>()
    private var state = KeyboardUiState()
    private var engine: SessionEngine? = null
    private var engineGeneration = -1L
    private var engineSchemeRevision = -1L // worker only
    private var engineMode: ChineseInputMode? = null // worker only
    private var composition = Composition()
    private var pendingCommit: Long? = null // worker only
    private val queuedOperations = ArrayDeque<() -> Unit>() // worker only
    @Volatile private var generation = 0L
    @Volatile private var desiredSchemeRevision = 0L
    @Volatile private var desiredMode = ChineseInputMode.T9Shuangpin
    private var closed = false

    fun start(bridge: EditorActionBridge, schemeRevision: Long = 0) {
        generation++
        val changedScheme = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        editor?.detach()
        editor = bridge
        panel = if (bridge.route.allowChinese) chinesePanel() else bridge.route.panel
        previousPanels.clear()
        state = state.copy(
            composition = Composition(),
            enterLabel = bridge.route.enterLabel,
            allowChinese = bridge.route.allowChinese,
            privateInput = bridge.route.privateInput,
            schemeHints = state.schemeHints.takeUnless { changedScheme },
        )
        publish()
        if (bridge.route.allowChinese) {
            val leftContext = bridge.readLeftContext()
            submit { token ->
                val native = prepareEngine(token)
                native.setContext(leftContext)
                Effect()
            }
        }
    }

    fun finish() {
        val token = ++generation
        editor?.detach()
        editor = null
        state = state.copy(composition = Composition())
        publish()
        resetEngine(token, clearContext = true)
    }

    fun settings(settings: KeyboardSettings) {
        val modeChanged = state.settings.chineseMode != settings.chineseMode
        desiredMode = settings.chineseMode
        state = state.copy(settings = settings)
        if (modeChanged && Panels.isChinese(panel) && editor?.route?.allowChinese == true) {
            panel = chinesePanel()
            invalidateComposition(clearContext = false)
        } else {
            if (modeChanged) {
                submit { token ->
                    prepareEngine(token)
                    Effect()
                }
            }
            publish()
        }
    }

    fun userDictionaryChanged() {
        if (editor?.route?.allowChinese != true) return
        submit {
            val active = engine
            if (!composition.active || active == null) Effect()
            else {
                active.refreshDictionary()
                Effect(composition = active.snapshot().composition)
            }
        }
    }

    fun updateSelection(
        connection: InputConnection?,
        oldStart: Int,
        oldEnd: Int,
        start: Int,
        end: Int,
        composingStart: Int = -1,
        composingEnd: Int = -1,
    ) {
        val bridge = editor ?: return
        if (bridge.matches(connection) && bridge.selectionChanged(oldStart, oldEnd, start, end, composingStart, composingEnd)) {
            invalidateComposition(clearContext = true)
        }
    }

    private fun invalidateComposition(clearContext: Boolean = false) {
        val token = ++generation
        editor?.discardComposition()
        state = state.copy(composition = Composition())
        publish()
        resetEngine(token, clearContext)
    }

    private fun resetEngine(token: Long, clearContext: Boolean = false) {
        submit {
            engine?.let { native ->
                native.clear()
                if (clearContext) native.setContext(null)
            }
            engineGeneration = token
            Effect(composition = Composition())
        }
    }

    fun commitDictation(value: String) {
        val bridge = editor?.takeIf { it.isCurrent() && !it.route.privateInput } ?: return
        deliverDirect(bridge, KeyboardAction.Text(value), dictated = true)
    }

    fun permitsVoice() = editor?.let { it.isCurrent() && !it.route.privateInput } == true

    fun voiceStatus(status: String, level: Int = 0, recording: Boolean = false, error: Boolean = false) {
        state = state.copy(voiceStatus = status, voiceLevel = level, voiceRecording = recording, voiceError = error)
        publish()
    }

    fun accept(action: KeyboardAction) {
        val bridge = editor?.takeIf { it.isCurrent() } ?: return
        when (action) {
            is KeyboardAction.Switch -> switch(action.panelId)
            KeyboardAction.Return -> {
                if (previousPanels.isNotEmpty()) {
                    val previous = previousPanels.removeLast()
                    panel = if (Panels.isChinese(previous)) chinesePanel() else previous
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
                    if (!Panels.isChinese(source) || (!composition.active &&
                            (action is KeyboardAction.Text || action is KeyboardAction.Cursor ||
                                action == KeyboardAction.Backspace || action == KeyboardAction.Enter))) {
                        return@submit Effect(direct = action)
                    }
                    ChineseAction(action, prepareEngine(token)).apply()
                }
            }
        }
    }

    private fun chinesePanel() = state.settings.chineseMode.panelId

    private fun switch(requested: String) {
        val destination = if (Panels.isChinese(requested)) chinesePanel() else requested
        if (destination == panel || destination !in panelIds) return
        val bridge = editor ?: return
        if (Panels.isChinese(destination) && !bridge.route.allowChinese) return
        if (Panels.isChinese(panel)) {
            submit { token ->
                if (!composition.active) Effect()
                else ChineseAction(KeyboardAction.Enter, prepareEngine(token)).finishComposition()
            }
        }
        if (Panels.isChinese(destination) || destination == Panels.English) {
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
        val revision = desiredSchemeRevision
        if (engineSchemeRevision != revision) {
            engine?.close()
            engine = null
            engineGeneration = -1L
            engineMode = null
            engineSchemeRevision = revision
        }
        val value = engine ?: engineFactory().also { engine = it }
        val mode = desiredMode
        if (engineMode != mode) {
            value.setMode(mode)
            engineMode = mode
            composition = Composition()
        }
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
            if (pendingCommit != null && pendingCommit != token) {
                pendingCommit = null
                queuedOperations.clear()
                engineGeneration = -1L
            }
            if (pendingCommit == token) queuedOperations.addLast { runOperation(token, operation) }
            else runOperation(token, operation)
        }
    }

    private fun runOperation(token: Long, operation: (Long) -> Effect) {
        if (generation != token) return
        try {
            val effect = operation(token)
            val hints = engine?.schemeHints.takeIf { engineSchemeRevision == desiredSchemeRevision }
            if (effect.candidate) pendingCommit = token
            else effect.composition?.let { composition = it }
            postToUi {
                val bridge = if (generation == token) editor?.takeIf { it.isCurrent() } else null
                if (bridge != null) {
                    if (hints != null && state.schemeHints != hints) {
                        state = state.copy(schemeHints = hints)
                        publish()
                    }
                    deliver(bridge, effect, token)
                } else if (effect.candidate) {
                    settleCommit(token, effect, EditorActionBridge.CommitResult.Blocked)
                }
            }
        } catch (_: Exception) {
            resetAfterError(token)
        } catch (_: LinkageError) {
            resetAfterError(token)
        }
    }

    private fun settleCommit(token: Long, effect: Effect, result: EditorActionBridge.CommitResult) {
        if (closed) return
        worker.execute {
            if (pendingCommit != token) return@execute
            pendingCommit = null
            try {
                if (effect.checkpoint) engine?.settle(!result.blocked)
                if (result == EditorActionBridge.CommitResult.Confirmed || result == EditorActionBridge.CommitResult.Dispatched) {
                    if (!effect.checkpoint) engine?.clear()
                    effect.composition?.let { composition = it }
                } else if (result == EditorActionBridge.CommitResult.Unconfirmed) {
                    engine?.clear()
                    composition = Composition()
                }
                while (pendingCommit == null && queuedOperations.isNotEmpty()) queuedOperations.removeFirst()()
            } catch (_: Exception) {
                resetAfterError(token)
            } catch (_: LinkageError) {
                resetAfterError(token)
            }
        }
    }

    private fun resetAfterError(token: Long) {
        pendingCommit = null
        queuedOperations.clear()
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

    private fun deliver(bridge: EditorActionBridge, effect: Effect, token: Long) {
        if (effect.commit != null) {
            val result = if (effect.candidate) bridge.commitCandidate(effect.commit)
            else bridge.commit(effect.commit)
            if (editor !== bridge || generation != token) {
                if (effect.candidate) settleCommit(token, effect, EditorActionBridge.CommitResult.Blocked)
                return
            }
            if (result.blocked) {
                if (effect.candidate) settleCommit(token, effect, EditorActionBridge.CommitResult.Blocked)
                if (bridge.isCurrent()) reportCommitIssue(result)
                return
            }
            if (result == EditorActionBridge.CommitResult.Unconfirmed) {
                invalidateComposition()
                if (bridge.isCurrent()) reportCandidateRejected()
                return
            }
            if (effect.candidate) settleCommit(token, effect, result)
            effect.learning?.takeIf { result == EditorActionBridge.CommitResult.Confirmed && bridge.route.allowLearning }?.let { phrase ->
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
                bridge.discardComposition()
            } else if (!state.composition.active) bridge.startComposition()
            state = state.copy(composition = it)
            publish()
        }
        effect.direct?.let { deliverDirect(bridge, it) }
    }

    private fun deliverDirect(bridge: EditorActionBridge, action: KeyboardAction, dictated: Boolean = false) {
        when (action) {
            is KeyboardAction.Text -> reportCommitIssue(bridge.commit(action.value, action.cursorInsidePair, dictated))
            is KeyboardAction.Cursor -> bridge.moveCursorBy(action.delta)
            KeyboardAction.Backspace -> bridge.backspace()
            KeyboardAction.Enter -> bridge.enter()
            else -> Unit
        }
    }

    private fun reportCommitIssue(result: EditorActionBridge.CommitResult) = when (result) {
        EditorActionBridge.CommitResult.Blocked -> reportUnsupportedCommit()
        EditorActionBridge.CommitResult.SelectionRequired -> reportSelectionRequired()
        EditorActionBridge.CommitResult.EditorComposing -> reportEditorComposing()
        EditorActionBridge.CommitResult.ContextChanged -> reportContextChanged()
        EditorActionBridge.CommitResult.Unconfirmed -> reportCandidateRejected()
        EditorActionBridge.CommitResult.Dispatched, EditorActionBridge.CommitResult.Confirmed -> Unit
    }

    override fun close() {
        if (closed) return
        closed = true
        generation++
        editor?.detach()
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
        val checkpoint: Boolean = false,
    )

    private inner class ChineseAction(private val action: KeyboardAction, private val native: SessionEngine) {
        fun apply(): Effect {
            var checkpoint = false
            when (val operation = action) {
                is KeyboardAction.Pinyin -> native.pinyin(operation.letter)
                is KeyboardAction.Digit -> {
                    checkpoint = operation.value == 0 && composition.active
                    if (checkpoint) native.checkpoint()
                    native.key(operation.value)
                }
                is KeyboardAction.Select -> {
                    val index = if (composition.candidates.getOrNull(operation.index) == operation.candidate) operation.index
                    else composition.candidates.indexOfFirst { it.sameWord(operation.candidate) }
                    if (index < 0) return Effect()
                    native.checkpoint()
                    checkpoint = true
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
                is KeyboardAction.Text -> {
                    // P0-1: Space confirms candidate #1 while composing (idle Space already routed to direct).
                    if (operation.value == " ") {
                        return finishComposition()
                    }
                    return finishComposition().copy(direct = operation)
                }
                KeyboardAction.Enter -> {
                    return finishComposition()
                }
                is KeyboardAction.Cursor -> {
                    native.clear()
                    native.setContext(null)
                    return Effect(composition = Composition(), direct = operation)
                }
                else -> return Effect()
            }
            val snapshot = native.snapshot()
            val candidate = snapshot.committed != null && (snapshot.action == "Commit" || action is KeyboardAction.Select)
            if (checkpoint && !candidate) native.settle(keep = true)
            return Effect(
                snapshot.composition,
                if (snapshot.action == "DirectPunctuation") "，" else snapshot.committed,
                learning = snapshot.learning,
                candidate = candidate,
                checkpoint = checkpoint && candidate,
            )
        }

        fun finishComposition(): Effect {
            val index = composition.candidates
                .indexOfFirst { it.consumedSyllables == composition.syllableCount }
                .takeIf { it >= 0 }
                ?: if (composition.candidates.isNotEmpty()) 0 else -1
            if (index >= 0) {
                native.checkpoint()
                native.select(index)
                val result = native.snapshot()
                return Effect(
                    result.composition,
                    checkNotNull(result.committed),
                    learning = result.learning,
                    candidate = true,
                    checkpoint = true,
                )
            }
            return Effect(Composition(), composition.preedit, candidate = true)
        }

        private fun Candidate.sameWord(other: Candidate) = text == other.text && pinyin == other.pinyin && consumedSyllables == other.consumedSyllables
    }

    private companion object {
        val panelIds = setOf(Panels.Chinese, Panels.FullPinyin, Panels.English, Panels.Number, Panels.Symbols)
    }
}
