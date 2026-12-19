package org.zacard.migalaime.app

import android.view.inputmethod.InputConnection
import org.zacard.migalaime.spi.MixedPosition
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.UtilityKind
import java.io.Closeable
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicLong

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
    private val reranker: NeuralRerankerSession? = null,
) : Closeable {
    private var editor: EditorActionBridge? = null
    private var panel = Panels.Chinese
    private val previousPanels = ArrayDeque<String>()
    private var state = KeyboardUiState()
    private var rollingContext = ""
        set(value) {
            field = value
            rollingContextVolatile = value
        }
    @Volatile private var rollingContextVolatile = ""
    @Volatile private var allowAiVolatile = false
    // Each enabled period has its own token so work queued before a toggle cannot reappear.
    @Volatile private var predictionToken: Any? = Any()
    private val compositionRevision = AtomicLong(0L)
    private var activeUiCompRev = 0L // UI thread only
    private var displayEpoch = 0L
    private var engine: SessionEngine? = null
    private var engineGeneration = -1L
    private var engineSchemeRevision = -1L // worker only
    private var engineMode: ChineseInputMode? = null // worker only
    private var engineFuzzyFlags: Int = -1 // worker only
    // The native preedit folds ASCII case. Keep the typed case for full-pinyin
    // Enter, trimming the consumed prefix only after a successful selection.
    private var typedLetters = ""
    private var composition = Composition()
        set(value) {
            field = value
            if (engineMode != ChineseInputMode.QwertyQuanpin || !value.active) {
                typedLetters = ""
            } else {
                val letters = value.preedit.filter(Char::isLetter)
                val remaining = typedLetters.takeLast(letters.length)
                typedLetters = if (remaining.equals(letters, ignoreCase = true)) remaining else letters
            }
        }
    private var inputVersion = 0L // worker, changes only with the decoded composition
    private var lastDecode = 0L // UI, last queued mutation awaiting delivery
    private var predictionId = 0L // UI, invalidates even a repeated prediction with the same text
    private var preferredTopCandidate: Candidate? = null // worker only
    private var englishPrefix = "" // worker only
    private var englishWordBroken = false // worker only
    private var workerEnglishEpoch = -1L // worker only
    private val englishEpoch = AtomicLong(0L)
    private var pendingCommit: Long? = null // worker only
    private val queuedOperations = ArrayDeque<() -> Unit>() // worker only
    @Volatile private var generation = 0L
    @Volatile private var desiredSchemeRevision = 0L
    private var desiredMode = ChineseInputMode.T9Shuangpin
    private var desiredFuzzyFlags = 0
    private var closed = false

    // Run dictionary validation concurrently with host/clipboard setup. This job
    // owns no editor, context or UI and shares the FIFO used by prepareEngine.
    fun warmEngine(schemeRevision: Long) {
        if (closed) return
        worker.execute {
            if (engine == null) {
                try {
                    engine = engineFactory()
                    engineSchemeRevision = schemeRevision
                } catch (_: LinkageError) {
                    // Native library unavailable. Retry through the normal error path.
                } catch (_: Exception) {
                    // Normal startup retries and reports through reportEngineError.
                }
            }
        }
    }

    fun beginCursorDrag(): ((Int) -> Boolean)? {
        val bridge = editor ?: return null
        val session = state.sessionId
        fun valid() = editor === bridge && state.sessionId == session && !state.decoding &&
            !state.composition.active && state.voiceStatus.isEmpty() && bridge.isCurrent()
        if (!valid()) return null
        val move = bridge.beginCursorDrag() ?: return null
        var moved = false
        return step@{ delta ->
            if (!valid() || !move(delta) || !valid()) return@step false
            if (!moved) {
                moved = true
                invalidateComposition(clearContext = true)
            }
            true
        }
    }

    fun start(bridge: EditorActionBridge, schemeRevision: Long = 0, clipboardSnippet: String? = null) {
        generation++
        state = state.copy(sessionId = generation, inputVersion = 0, notice = "", decoding = false)
        englishEpoch.incrementAndGet()
        compositionRevision.incrementAndGet()
        reranker?.cancelPending()
        val changedScheme = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        editor?.detach()
        editor = bridge
        panel = if (bridge.route.allowChinese) chinesePanel() else bridge.route.panel
        previousPanels.clear()
        val leftContext = if (bridge.route.allowChinese && bridge.route.allowLearning) bridge.readLeftContext() else null
        rollingContext = if (bridge.route.allowChinese && bridge.route.allowLearning && !bridge.route.privateInput) {
            leftContext?.takeLast(MAX_ROLLING_CONTEXT).orEmpty()
        } else {
            ""
        }
        allowAiVolatile = isAiActiveFor(bridge)
        val safeClip = clipboardSnippet?.takeIf { !bridge.route.privateInput && bridge.route.allowLearning }
        state = state.copy(
            composition = Composition(),
            predictions = emptyList(),
            enterLabel = bridge.route.enterLabel,
            allowChinese = bridge.route.allowChinese,
            englishSymbols = !Panels.isChinese(panel),
            privateInput = bridge.route.privateInput,
            schemeHints = state.schemeHints.takeUnless { changedScheme },
            aiModelActive = allowAiVolatile,
            aiPromotedText = null,
            clipboardSuggestion = safeClip,
        )
        publish()
        if (bridge.route.allowChinese) {
            submit(tracksInput = false) { token ->
                val native = prepareEngine(token)
                native.setContext(leftContext)
                Effect()
            }
        }
    }

    fun finish() {
        val token = ++generation
        state = state.copy(sessionId = token, inputVersion = 0, notice = "", decoding = false)
        englishEpoch.incrementAndGet()
        compositionRevision.incrementAndGet()
        reranker?.cancelPending()
        rollingContext = ""
        allowAiVolatile = false
        editor?.detach()
        editor = null
        state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null, clipboardSuggestion = null)
        publish()
        resetEngine(token, clearContext = true)
    }

    fun refreshAiStatus() {
        val active = isAiActiveFor(editor)
        allowAiVolatile = active
        if (state.aiModelActive != active) {
            state = state.copy(aiModelActive = active, aiPromotedText = if (active) state.aiPromotedText else null)
            publish()
        }
    }

    private fun isAiActiveFor(bridge: EditorActionBridge?): Boolean {
        if (!state.settings.neuralRerankEnabled) return false
        if (reranker?.isModelReady() != true) return false
        if (bridge == null) return true
        return bridge.route.allowChinese && bridge.route.allowLearning && !bridge.route.privateInput
    }

    fun settings(settings: KeyboardSettings) {
        val modeChanged = state.settings.chineseMode != settings.chineseMode
        val fuzzyChanged = state.settings.fuzzyFlags != settings.fuzzyFlags
        if (!settings.neuralRerankEnabled) reranker?.cancelPending()
        val activeAi = settings.neuralRerankEnabled && reranker?.isModelReady() == true &&
            (editor?.let { it.route.allowChinese && it.route.allowLearning && !it.route.privateInput } ?: true)
        allowAiVolatile = activeAi
        if (state.settings.nextWordPredictionEnabled != settings.nextWordPredictionEnabled) {
            predictionToken = if (settings.nextWordPredictionEnabled) Any() else null
        }
        state = state.copy(
            settings = settings,
            predictions = if (settings.nextWordPredictionEnabled) state.predictions else emptyList(),
            aiModelActive = activeAi,
            aiPromotedText = state.aiPromotedText.takeIf {
                settings.neuralRerankEnabled && (state.composition.active || settings.nextWordPredictionEnabled)
            },
        )
        if (modeChanged && Panels.isChinese(panel) && editor?.route?.allowChinese == true) {
            panel = chinesePanel()
            displayEpoch++
            activeUiCompRev = 0L
            reranker?.cancelPending()
            editor?.discardComposition()
            state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
            publish()
            submit { token ->
                prepareEngine(token).clear()
                preferredTopCandidate = null
                Effect(composition = Composition())
            }
        } else {
            if (modeChanged || fuzzyChanged) {
                submit { token ->
                    val native = prepareEngine(token)
                    if (fuzzyChanged && composition.active) {
                        Effect(composition = native.snapshot().composition)
                    } else {
                        Effect()
                    }
                }
            }
            publish()
        }
    }

    fun userDictionaryChanged() {
        val route = editor?.route ?: return
        if (!route.allowChinese && !route.allowEnglishSuggestions) return
        // A queued model reply was filtered against the previous dictionary.
        // Invalidate it before the worker refresh, including a held UI callback.
        predictionId++
        predictionToken = if (state.settings.nextWordPredictionEnabled) Any() else null
        reranker?.cancelPending()
        if (state.predictions.isNotEmpty()) {
            state = state.copy(predictions = emptyList(), aiPromotedText = null, predictionId = predictionId)
            publish()
        }
        submit {
            val active = engine ?: return@submit Effect()
            active.refreshDictionary()
            if (composition.active) {
                Effect(composition = active.snapshot().composition)
            } else if (englishPrefix.isNotEmpty()) {
                Effect(
                    englishComposition = Composition(
                        preedit = englishPrefix,
                        candidates = active.suggestEnglish(englishPrefix, 16),
                    ),
                    englishEpoch = workerEnglishEpoch,
                )
            } else {
                Effect()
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
        if (bridge.matches(connection) && bridge.selectionChanged(oldStart, oldEnd, start, end, composingStart, composingEnd,
                activeKeyboardSession = true)) {
            // Retire gestures even when the first decoder result hasn't reached the panel yet.
            state = state.copy(sessionId = generation + 1, notice = "")
            invalidateComposition(clearContext = true)
        }
    }

    private fun invalidateComposition(clearContext: Boolean = false) {
        val token = ++generation
        state = state.copy(inputVersion = 0, decoding = false)
        englishEpoch.incrementAndGet()
        compositionRevision.incrementAndGet()
        reranker?.cancelPending()
        if (clearContext) rollingContext = ""
        editor?.discardComposition()
        state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
        publish()
        resetEngine(token, clearContext)
    }

    private fun resetEngine(token: Long, clearContext: Boolean = false) {
        submit(tracksInput = false) {
            engine?.let { native ->
                native.clear()
                if (clearContext) native.setContext(null)
            }
            preferredTopCandidate = null
            englishPrefix = ""
            englishWordBroken = false
            engineGeneration = token
            inputVersion = 0
            composition = Composition()
            Effect(composition = composition)
        }
    }

    fun commitDictation(rawText: String, previousSegment: String = ""): String? {
        val bridge = editor?.takeIf { it.isCurrent() && !it.route.privateInput } ?: return null
        val value = dictationCommitText(rawText, previousSegment)
        if (value.isEmpty()) return null
        if (panel == Panels.English && state.composition.active) {
            englishEpoch.incrementAndGet()
            state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
            publish()
        }
        return value.takeIf { deliverDirect(bridge, KeyboardAction.Text(it), dictated = true) }
    }

    fun permitsVoice() = editor?.let { it.isCurrent() && !it.route.privateInput } == true

    fun voiceStatus(status: String, level: Int = 0, recording: Boolean = false, error: Boolean = false) {
        state = state.copy(voiceStatus = status, voiceLevel = level, voiceRecording = recording, voiceError = error)
        publish()
    }

    fun captureCandidatePosition(): () -> Boolean = editor?.captureCandidatePosition() ?: { false }

    fun captureMixedPosition(): MixedPosition? = editor?.captureMixedPosition()

    fun accept(action: KeyboardAction) {
        val bridge = editor?.takeIf { it.isCurrent() } ?: return
        if (action is KeyboardAction.DismissPredictions) {
            if (action.id == predictionId && state.predictions.isNotEmpty() && !state.composition.active) {
                predictionId++
                predictionToken = if (state.settings.nextWordPredictionEnabled) Any() else null
                state = state.copy(predictions = emptyList(), aiPromotedText = null)
                publish()
            }
            return
        }
        if (action is KeyboardAction.SelectPrediction && (action.id != predictionId || state.composition.active ||
                action.text.isEmpty() || action.text !in state.predictions)) return
        // Keep the old strip inert until the next frame so its coordinates cannot activate toolbar buttons.
        if (action is KeyboardAction.Pinyin || action is KeyboardAction.Digit || action is KeyboardAction.Mixed || action is KeyboardAction.Block ||
            action is KeyboardAction.Select || action is KeyboardAction.Text || action is KeyboardAction.Utility || action is KeyboardAction.SelectPrediction ||
            action == KeyboardAction.Backspace || action == KeyboardAction.Clear || action == KeyboardAction.Enter) {
            predictionId++
            predictionToken = if (state.settings.nextWordPredictionEnabled) Any() else null
        }
        when (action) {
            is KeyboardAction.Utility -> {
                if (!Panels.isChinese(panel) || !bridge.route.allowChinese || bridge.route.privateInput) return
                submit { token ->
                    val native = prepareEngine(token)
                    val expected = if (action.kind == UtilityKind.Period) UtilityKind.Comma else action.kind
                    if (engineMode != action.mode || action.version != inputVersion || composition.utility(action.mode) != expected) {
                        return@submit Effect(notice = "拼音已更新，请重按")
                    }
                    when (action.kind) {
                        UtilityKind.Comma -> Effect(direct = KeyboardAction.Text("，"))
                        UtilityKind.Period -> Effect(direct = KeyboardAction.Text("。"))
                        UtilityKind.Clear -> ChineseAction(KeyboardAction.Clear, native).apply()
                        UtilityKind.Split -> ChineseAction(KeyboardAction.Pinyin('\''), native).apply()
                    }
                }
            }
            is KeyboardAction.Mixed -> {
                if (!Panels.isChinese(panel) || !bridge.route.allowChinese || bridge.route.privateInput) return
                val position = action.position ?: bridge.captureMixedPosition()
                if (!position.isCurrent()) return
                state = state.copy(clipboardSuggestion = null)
                submit { token ->
                    val native = prepareEngine(token)
                    if (!composition.active) {
                        native.setContext(null)
                        Effect(composition = Composition(), direct = action.copy(position = position))
                    } else {
                        ChineseAction(action, native).mixed(action.value).copy(mixedPosition = position)
                    }
                }
            }
            KeyboardAction.DismissClipboard -> {
                if (state.clipboardSuggestion != null) {
                    state = state.copy(clipboardSuggestion = null)
                    publish()
                }
            }
            KeyboardAction.PasteClipboard -> {
                val snippet = state.clipboardSuggestion
                state = state.copy(clipboardSuggestion = null)
                publish()
                if (!snippet.isNullOrEmpty() && !bridge.route.privateInput) {
                    deliverDirect(bridge, KeyboardAction.Text(snippet, verbatim = true))
                }
            }
            is KeyboardAction.EditCommand -> {
                if (Panels.isChinese(panel) && state.composition.active) {
                    invalidateComposition(clearContext = true)
                } else if (panel == Panels.English && state.composition.active) {
                    englishEpoch.incrementAndGet()
                    state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
                    publish()
                }
                rollingContext = ""
                bridge.performEdit(action.kind)
            }
            is KeyboardAction.Switch -> switch(action.panelId)
            KeyboardAction.Return -> {
                englishEpoch.incrementAndGet()
                if (panel == Panels.English && state.composition.active) {
                    state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
                }
                if (previousPanels.isNotEmpty()) {
                    val previous = previousPanels.removeLast()
                    panel = if (Panels.isChinese(previous)) chinesePanel() else previous
                    publish()
                } else if (panel == Panels.Number && !bridge.route.privateInput) {
                    panel = Panels.English
                    publish()
                } else if ((panel == Panels.Edit || panel == Panels.Phrases) && bridge.route.allowChinese) {
                    panel = chinesePanel()
                    publish()
                }
            }
            KeyboardAction.Voice -> if (!bridge.route.privateInput) voice()
            is KeyboardAction.SelectPrediction -> {
                if (!bridge.route.allowLearning || bridge.route.privateInput) return
                val next = (rollingContext + action.text).takeLast(MAX_ROLLING_CONTEXT)
                submit { token ->
                    prepareEngine(token)
                    if (composition.active) return@submit Effect()
                    Effect(composition = composition, commit = action.text, candidate = true, predictContext = next)
                }
            }
            KeyboardAction.Clear -> {
                if (panel == Panels.English) {
                    englishEpoch.incrementAndGet()
                    if (state.composition.active || state.predictions.isNotEmpty() || state.aiPromotedText != null) {
                        state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
                        publish()
                    }
                    return
                }
                if (!bridge.route.allowChinese) return
                displayEpoch++
                activeUiCompRev = 0L
                reranker?.cancelPending()
                submit { token ->
                    if (composition.active) ChineseAction(action, prepareEngine(token)).apply()
                    else Effect(composition = Composition())
                }
            }
            else -> {
                // Auto-hide clipboard banner once user begins typing
                if (state.clipboardSuggestion != null && (action is KeyboardAction.Digit || action is KeyboardAction.Pinyin || action is KeyboardAction.Text)) {
                    state = state.copy(clipboardSuggestion = null)
                }
                val englishSuggestActive = panel == Panels.English && bridge.route.allowEnglishSuggestions
                if (!bridge.route.allowChinese && !englishSuggestActive) {
                    deliverDirect(bridge, action)
                    return
                }
                val source = panel
                val submitted = if (action is KeyboardAction.Select && action.version == null) {
                    action.copy(version = state.inputVersion)
                } else action
                val position = if (submitted is KeyboardAction.Select) {
                    bridge.captureCandidatePosition()
                } else null
                val displayedPrefix = state.composition.preedit
                if (source == Panels.English && submitted is KeyboardAction.Select &&
                    state.composition.candidates.getOrNull(submitted.index) != submitted.candidate) return
                val allowEn = bridge.route.allowEnglishSuggestions
                val epochSnap = englishEpoch.get()
                submit { token ->
                    if (source == Panels.English) {
                        if (!allowEn) return@submit Effect(direct = action)
                        if (action is KeyboardAction.Select && displayedPrefix != englishPrefix) return@submit Effect()
                        return@submit EnglishAction(action, token, epochSnap).apply().copy(candidatePosition = position)
                    }
                    englishPrefix = ""
                    englishWordBroken = false
                    if (!Panels.isChinese(source) || (!composition.active &&
                            (action is KeyboardAction.Text || action is KeyboardAction.Cursor ||
                                action == KeyboardAction.Backspace || action == KeyboardAction.Enter))) {
                        engine?.setContext(null)
                        return@submit Effect(direct = action)
                    }
                    ChineseAction(submitted, prepareEngine(token)).apply().copy(candidatePosition = position)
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
        englishEpoch.incrementAndGet()
        if (panel == Panels.English && state.composition.active) {
            state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
        }
        if (Panels.isChinese(panel)) {
            submit(tracksInput = false) { token ->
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

    private fun publish() {
        if ((panel == Panels.English || Panels.isChinese(panel)) && state.englishSymbols != (panel == Panels.English)) {
            state = state.copy(englishSymbols = panel == Panels.English)
        }
        render(panel, state)
    }

    private fun prepareEngine(token: Long): SessionEngine {
        val revision = desiredSchemeRevision
        if (engineSchemeRevision != revision) {
            engine?.close()
            engine = null
            engineGeneration = -1L
            engineMode = null
            engineFuzzyFlags = -1
            engineSchemeRevision = revision
        }
        val value = engine ?: engineFactory().also { engine = it }
        val mode = desiredMode
        if (engineMode != mode) {
            value.setMode(mode)
            engineMode = mode
            composition = Composition()
            preferredTopCandidate = null
        }
        val fuzzy = desiredFuzzyFlags
        if (engineFuzzyFlags != fuzzy) {
            value.setFuzzy(fuzzy)
            engineFuzzyFlags = fuzzy
        }
        if (engineGeneration != token) {
            value.clear()
            inputVersion = 0
            composition = Composition()
            preferredTopCandidate = null
            englishPrefix = ""
            englishWordBroken = false
            engineGeneration = token
        }
        return value
    }

    private fun submit(tracksInput: Boolean = true, operation: (Long) -> Effect) {
        val token = generation
        val predictionRequest = predictionToken
        val settings = state.settings
        val display = displayEpoch
        if (closed) return
        // A held choice must wait for every preceding edit, including delete, clear and selection.
        val request = if (tracksInput) ++lastDecode else null
        if (request != null && !state.decoding) {
            state = state.copy(decoding = true)
            publish()
        }
        worker.execute {
            if (generation != token) return@execute
            if (pendingCommit != null && pendingCommit != token) {
                pendingCommit = null
                queuedOperations.clear()
                engineGeneration = -1L
            }
            val run = {
                desiredMode = settings.chineseMode
                desiredFuzzyFlags = settings.fuzzyFlags
                runOperation(token, predictionRequest, display) { operation(it).copy(decoded = request) }
            }
            if (pendingCommit == token) queuedOperations.addLast(run) else run()
        }
    }

    private fun runOperation(token: Long, predictionRequest: Any?, display: Long, operation: (Long) -> Effect) {
        if (generation != token) return
        try {
            var effect = operation(token)
            val compRev = compositionRevision.incrementAndGet()
            val hints = engine?.schemeHints.takeIf { engineSchemeRevision == desiredSchemeRevision }

            // Nova #1/#2: Run Stage-2 AI rerank inside a 10 ms synchronous anti-flicker window
            // on the background decoder thread (zero UI block!), falling back to async if > 10 ms.
            val stage1Comp = effect.composition
            val previousVersion = inputVersion
            if (stage1Comp != null && stage1Comp != composition) inputVersion++
            effect = effect.copy(version = inputVersion, previousVersion = previousVersion)
            if (!effect.candidate && stage1Comp != null && stage1Comp.active && allowAiVolatile && reranker != null) {
                val ctxSnapshot = rollingContextVolatile
                val syncOutcome = reranker.rerankWithSyncWindow(ctxSnapshot, stage1Comp, syncBudgetMs = 10L) { _, lateOutcome ->
                    postToUi {
                        applyLateAsyncRerank(token, compRev, stage1Comp.preedit, lateOutcome)
                    }
                }
                if (syncOutcome != null && generation == token && compositionRevision.get() == compRev) {
                    val mergedComp = stage1Comp.copy(
                        candidates = syncOutcome.candidates,
                        pinyinChoices = syncOutcome.pinyinChoices,
                    )
                    preferredTopCandidate = syncOutcome.candidates.firstOrNull()
                    effect = effect.copy(
                        composition = mergedComp,
                        aiPromoted = syncOutcome.candidates.firstOrNull()?.text?.takeIf { syncOutcome.promoted },
                    )
                }
            } else if (stage1Comp != null && !stage1Comp.active && !effect.mixed && effect.direct == null &&
                predictionRequest != null && predictionRequest === predictionToken &&
                (effect.commit != null || effect.predictContext != null)
            ) {
                // Post-commit next-word predictions (Stage-1 lexicon/bigrams + Stage-2 local GPT-2 LM)!
                val nextCtx = effect.predictContext
                    ?: (rollingContextVolatile + effect.commit.orEmpty()).takeLast(MAX_ROLLING_CONTEXT)
                val seeds = engine?.predictNext(nextCtx, 10).orEmpty()
                if (seeds.isNotEmpty() && allowAiVolatile && reranker != null) {
                    val excluded = engine?.predictionExclusions(nextCtx).orEmpty()
                    val syncPred = reranker.predictWithSyncWindow(nextCtx, seeds, excluded = excluded) { _, latePred ->
                        postToUi {
                            if (predictionRequest === predictionToken) {
                                applyLateAsyncPrediction(token, compRev, nextCtx, latePred)
                            }
                        }
                    }
                    if (syncPred != null && generation == token && compositionRevision.get() == compRev) {
                        effect = effect.copy(
                            predictions = syncPred.predictions,
                            aiPromoted = syncPred.predictions.firstOrNull()?.takeIf { syncPred.promoted },
                        )
                    } else {
                        effect = effect.copy(predictions = seeds)
                    }
                } else {
                    reranker?.cancelPending()
                    effect = effect.copy(predictions = seeds)
                }
            } else if (stage1Comp != null) {
                reranker?.cancelPending()
            }

            // Keep `composition` on `worker` strictly aligned with the native engine's unreranked
            // index table so `Select` and Spacebar `preferredTopCandidate` resolve the exact native index!
            if (effect.candidate) pendingCommit = token
            else stage1Comp?.let { composition = it }
            postToUi {
                val bridge = if (generation == token) editor?.takeIf { it.isCurrent() } else null
                if (bridge != null) {
                    if (hints != null && state.schemeHints != hints) {
                        state = state.copy(schemeHints = hints)
                        publish()
                    }
                    try {
                        deliver(bridge, effect, token, compRev, predictionRequest, display)
                    } finally {
                        if (generation == token && effect.decoded == lastDecode && state.decoding) {
                            state = state.copy(decoding = false)
                            publish()
                        }
                    }
                } else if (effect.candidate) {
                    settleCommit(token, effect, EditorActionBridge.CommitResult.Blocked)
                }
            }
        } catch (error: Exception) {
            LocalEventLog.record(LocalEventLog.Event.Decode, error)
            resetAfterError(token)
        } catch (error: LinkageError) {
            LocalEventLog.record(LocalEventLog.Event.Decode, error)
            resetAfterError(token)
        }
    }

    private fun applyLateAsyncRerank(
        token: Long,
        expectedRev: Long,
        expectedPreedit: String,
        outcome: NeuralRerankerSession.RerankOutcome,
    ) {
        val bridge = editor ?: return
        if (closed || generation != token || activeUiCompRev != expectedRev || compositionRevision.get() != expectedRev) return
        if (!state.composition.active || state.composition.preedit != expectedPreedit) return
        if (!state.settings.neuralRerankEnabled) return
        val top = outcome.candidates.firstOrNull()
        state = state.copy(
            composition = state.composition.copy(
                candidates = outcome.candidates,
                pinyinChoices = outcome.pinyinChoices,
            ),
            aiPromotedText = top?.text?.takeIf { outcome.promoted },
            aiModelActive = isAiActiveFor(bridge),
        )
        publish()
        if (top != null) {
            worker.execute {
                if (generation == token && compositionRevision.get() == expectedRev &&
                    composition.active && composition.preedit == expectedPreedit) {
                    preferredTopCandidate = top
                }
            }
        }
    }

    private fun applyLateAsyncPrediction(
        token: Long,
        expectedRev: Long,
        expectedContext: String,
        outcome: NeuralRerankerSession.PredictionOutcome,
    ) {
        val bridge = editor ?: return
        if (closed || generation != token || activeUiCompRev != expectedRev || compositionRevision.get() != expectedRev) return
        if (state.composition.active || state.predictions.isEmpty() || rollingContext != expectedContext) return
        if (!state.settings.nextWordPredictionEnabled || !isAiActiveFor(bridge) || !bridge.isCurrent()) return
        val current = bridge.readLeftContext() ?: return
        if (!current.endsWith(expectedContext)) return
        state = state.copy(
            predictions = outcome.predictions,
            aiPromotedText = outcome.predictions.firstOrNull()?.takeIf { outcome.promoted },
            aiModelActive = isAiActiveFor(bridge),
        )
        publish()
    }

    private fun settleCommit(token: Long, effect: Effect, result: EditorActionBridge.CommitResult) {
        if (closed) return
        worker.execute {
            if (pendingCommit != token) return@execute
            pendingCommit = null
            try {
                if (effect.checkpoint) engine?.settle(!result.blocked)
                if (!result.blocked && result != EditorActionBridge.CommitResult.Unconfirmed) {
                    if (!effect.checkpoint) engine?.clear()
                    if (effect.mixed) engine?.setContext(null)
                    effect.predictContext?.let { engine?.setContext(it) }
                    effect.composition?.let { composition = it }
                } else if (result == EditorActionBridge.CommitResult.Unconfirmed) {
                    engine?.clear()
                    composition = Composition()
                } else {
                    inputVersion = effect.previousVersion
                }
                while (pendingCommit == null && queuedOperations.isNotEmpty()) queuedOperations.removeFirst()()
            } catch (error: Exception) {
                LocalEventLog.record(LocalEventLog.Event.Decode, error)
                resetAfterError(token)
            } catch (error: LinkageError) {
                LocalEventLog.record(LocalEventLog.Event.Decode, error)
                resetAfterError(token)
            }
        }
    }

    private fun resetAfterError(token: Long) {
        pendingCommit = null
        queuedOperations.clear()
        engineGeneration = -1L
        composition = Composition()
        preferredTopCandidate = null
        englishPrefix = ""
        englishWordBroken = false
        compositionRevision.incrementAndGet()
        postToUi {
            if (generation != token) return@postToUi
            reranker?.cancelPending()
            editor?.discardComposition()
            state = state.copy(decoding = false, inputVersion = 0)
            state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
            publish()
            reportEngineError()
        }
    }

    private fun learnConfirmed(phrase: ConfirmedPhrase) {
        worker.execute {
            try {
                checkNotNull(engine).learn(phrase)
            } catch (error: Exception) {
                LocalEventLog.record(LocalEventLog.Event.Learn, error)
                postToUi(reportEngineError)
            } catch (error: LinkageError) {
                LocalEventLog.record(LocalEventLog.Event.Learn, error)
                postToUi(reportEngineError)
            }
        }
    }

    private fun deliver(
        bridge: EditorActionBridge,
        effect: Effect,
        token: Long,
        compRev: Long,
        predictionRequest: Any?,
        display: Long,
    ) {
        effect.notice?.let { showNotice(it) }
        if (effect.commit != null) {
            val learn = effect.learning?.takeIf { bridge.route.allowLearning }?.let { phrase ->
                {
                    if (editor === bridge && generation == token) learnConfirmed(phrase)
                }
            }
            val result = if (effect.candidatePosition?.invoke() == false) EditorActionBridge.CommitResult.ContextChanged
            else if (effect.mixed) bridge.commitMixed(effect.commit, effect.mixedPosition, learn)
            else if (effect.candidate) bridge.commitCandidate(effect.commit, learn)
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
            if (result == EditorActionBridge.CommitResult.Truncated) showNotice("输入框截断了内容，请检查")
            if (effect.mixed && result == EditorActionBridge.CommitResult.Dispatched) showNotice("未确认输入，请检查原文")
            if (effect.mixed) {
                rollingContext = ""
            } else if (bridge.route.allowLearning && !bridge.route.privateInput) {
                rollingContext = (rollingContext + effect.commit).takeLast(MAX_ROLLING_CONTEXT)
            } else {
                rollingContext = ""
            }
        }
        effect.composition?.takeIf { display == displayEpoch }?.let {
            activeUiCompRev = compRev
            if (!it.active) {
                bridge.discardComposition()
            } else if (!state.composition.active) bridge.startComposition()
            val activeAi = isAiActiveFor(bridge)
            allowAiVolatile = activeAi
            val nextPredictions = if (!it.active && predictionRequest != null && predictionRequest === predictionToken &&
                effect.direct == null && bridge.route.allowLearning && !bridge.route.privateInput
            ) {
                effect.predictions
            } else {
                emptyList()
            }
            val showAiPromotion = activeAi && (it.active || effect.aiPromoted in nextPredictions)
            state = state.copy(
                composition = it,
                inputVersion = effect.version,
                predictionId = predictionId,
                predictions = nextPredictions,
                aiPromotedText = effect.aiPromoted.takeIf { showAiPromotion },
                aiModelActive = activeAi,
            )
            publish()
        }
        effect.englishReplace?.let { (prefix, selectedWord) ->
            if (panel == Panels.English && englishEpoch.get() == effect.englishEpoch) {
                val result = if (effect.candidatePosition?.invoke() == false) EditorActionBridge.CommitResult.ContextChanged
                else bridge.replaceEnglishPrefix(prefix, selectedWord) {
                    if (editor === bridge && generation == token && selectedWord.length >= 2) {
                        learnConfirmed(ConfirmedPhrase(selectedWord, "@en"))
                    }
                }
                state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
                publish()
                if (editor !== bridge || generation != token) return
                if (result.blocked) {
                    if (bridge.isCurrent()) reportCommitIssue(result)
                    return
                }
                if (result == EditorActionBridge.CommitResult.Unconfirmed) {
                    if (bridge.isCurrent()) reportCandidateRejected()
                    return
                }
                if (bridge.route.allowLearning && !bridge.route.privateInput) {
                    val base = if (rollingContext.endsWith(prefix)) rollingContext.dropLast(prefix.length) else rollingContext
                    rollingContext = (base + selectedWord).takeLast(MAX_ROLLING_CONTEXT)
                } else {
                    rollingContext = ""
                }
            }
            return
        }
        effect.direct?.let {
            if (state.predictions.isNotEmpty() || state.aiPromotedText != null) {
                state = state.copy(predictions = emptyList(), aiPromotedText = null)
                publish()
            }
            deliverDirect(bridge, it)
        }
        effect.englishComposition?.let { enComp ->
            if (panel == Panels.English && englishEpoch.get() == effect.englishEpoch) {
                activeUiCompRev = compRev
                if (state.composition != enComp || state.predictions.isNotEmpty() || state.aiPromotedText != null) {
                    state = state.copy(composition = enComp, predictions = emptyList(), aiPromotedText = null)
                    publish()
                }
                if (effect.probeEnglishAfterBackspace && !enComp.active && bridge.route.allowEnglishSuggestions) {
                    val probed = bridge.readEnglishWordBeforeCursor()
                    if (probed.isNotEmpty()) {
                        val ep = effect.englishEpoch
                        submit { tok ->
                            if (workerEnglishEpoch == ep && englishPrefix.isEmpty() && !englishWordBroken) {
                                val native = prepareEngine(tok)
                                englishPrefix = probed
                                val cands = native.suggestEnglish(probed, 16)
                                Effect(
                                    englishComposition = Composition(preedit = probed, candidates = cands),
                                    englishEpoch = ep,
                                )
                            } else {
                                Effect()
                            }
                        }
                    }
                }
            }
        }
    }

    private fun deliverDirect(bridge: EditorActionBridge, action: KeyboardAction, dictated: Boolean = false): Boolean {
        var textDispatched = false
        when (action) {
            is KeyboardAction.Mixed -> {
                rollingContext = ""
                val result = bridge.commitMixed(action.value, action.position)
                if (result == EditorActionBridge.CommitResult.Dispatched) showNotice("未确认输入，请检查原文")
                textDispatched = !result.blocked && result != EditorActionBridge.CommitResult.Unconfirmed
                reportCommitIssue(result)
            }
            is KeyboardAction.Text -> {
                // Read at delivery, after preceding queued commits and cursor moves.
                val resolved = if (action.value == "。" && !action.cursorInsidePair && !dictated &&
                    !action.verbatim && bridge.endsWithDecimalDigit()) {
                    "."
                } else {
                    action.value
                }
                val result = bridge.commit(resolved, action.cursorInsidePair, dictated)
                textDispatched = !result.blocked && result != EditorActionBridge.CommitResult.Unconfirmed
                if (textDispatched && bridge.route.allowLearning && !bridge.route.privateInput) {
                    rollingContext = (rollingContext + resolved).takeLast(MAX_ROLLING_CONTEXT)
                }
                reportCommitIssue(result)
            }
            is KeyboardAction.Cursor -> {
                rollingContext = ""
                bridge.moveCursorBy(action.delta)
            }
            is KeyboardAction.EditCommand -> {
                rollingContext = ""
                bridge.performEdit(action.kind)
            }
            KeyboardAction.Backspace -> {
                if (rollingContext.isNotEmpty()) rollingContext = rollingContext.dropLast(1)
                bridge.backspace()
            }
            KeyboardAction.Enter -> {
                rollingContext = ""
                bridge.enter()
                if (panel == Panels.Phrases) switch(Panels.Chinese)
            }
            else -> Unit
        }
        if (panel == Panels.Phrases && action is KeyboardAction.Text) {
            // Auto-return from Quick Phrases panel after inserting a phrase
            if (previousPanels.isNotEmpty()) {
                val prev = previousPanels.removeLast()
                panel = if (Panels.isChinese(prev)) chinesePanel() else prev
                publish()
            } else if (bridge.route.allowChinese) {
                panel = chinesePanel()
                publish()
            }
        }
        return textDispatched
    }

    private fun showNotice(message: String) {
        state = state.copy(notice = message, noticeId = state.noticeId + 1)
        publish()
    }

    private fun reportCommitIssue(result: EditorActionBridge.CommitResult) = when (result) {
        EditorActionBridge.CommitResult.Truncated -> showNotice("输入框截断了内容，请检查")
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
        compositionRevision.incrementAndGet()
        reranker?.cancelPending()
        rollingContext = ""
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
        val notice: String? = null,
        val version: Long = 0,
        val previousVersion: Long = 0,
        val decoded: Long? = null,
        val mixed: Boolean = false,
        val mixedPosition: MixedPosition? = null,
        val learning: ConfirmedPhrase? = null,
        val candidate: Boolean = false,
        val candidatePosition: (() -> Boolean)? = null,
        val checkpoint: Boolean = false,
        val aiPromoted: String? = null,
        val predictions: List<String> = emptyList(),
        val predictContext: String? = null,
        val englishComposition: Composition? = null,
        val englishReplace: Pair<String, String>? = null,
        val englishEpoch: Long = -1L,
        val probeEnglishAfterBackspace: Boolean = false,
    )

    private inner class EnglishAction(
        private val action: KeyboardAction,
        private val token: Long,
        private val epoch: Long,
    ) {
        fun apply(): Effect {
            if (workerEnglishEpoch != epoch) {
                workerEnglishEpoch = epoch
                englishPrefix = ""
                englishWordBroken = false
            }
            return when (val op = action) {
                is KeyboardAction.Text -> {
                    val ch = op.value.singleOrNull()
                    val isLetter = !op.cursorInsidePair && ch != null && (ch in 'a'..'z' || ch in 'A'..'Z')
                    val isInnerApostrophe = !op.cursorInsidePair && ch == '\'' && englishPrefix.isNotEmpty()
                    if ((isLetter && !englishWordBroken) || isInnerApostrophe) {
                        if (englishPrefix.length < 40) {
                            val native = prepareEngine(token)
                            englishPrefix += ch
                            val cands = native.suggestEnglish(englishPrefix, 16)
                            Effect(
                                direct = op,
                                englishComposition = Composition(preedit = englishPrefix, candidates = cands),
                                englishEpoch = epoch,
                            )
                        } else {
                            englishPrefix = ""
                            englishWordBroken = true
                            Effect(direct = op, englishComposition = Composition(), englishEpoch = epoch)
                        }
                    } else {
                        englishPrefix = ""
                        englishWordBroken = !op.cursorInsidePair && ch != null &&
                            (ch.isDigit() || ch == '_' || ch in 'a'..'z' || ch in 'A'..'Z')
                        Effect(direct = op, englishComposition = Composition(), englishEpoch = epoch)
                    }
                }
                KeyboardAction.Backspace -> {
                    englishWordBroken = false
                    if (englishPrefix.length > 1) {
                        englishPrefix = englishPrefix.dropLast(1)
                        val cands = prepareEngine(token).suggestEnglish(englishPrefix, 16)
                        Effect(
                            direct = op,
                            englishComposition = Composition(preedit = englishPrefix, candidates = cands),
                            englishEpoch = epoch,
                        )
                    } else {
                        englishPrefix = ""
                        Effect(
                            direct = op,
                            englishComposition = Composition(),
                            englishEpoch = epoch,
                            probeEnglishAfterBackspace = true,
                        )
                    }
                }
                is KeyboardAction.Select -> {
                    val prefix = englishPrefix
                    if (prefix.isEmpty()) return Effect()
                    englishPrefix = ""
                    englishWordBroken = false
                    Effect(
                        englishReplace = prefix to op.candidate.text,
                        englishComposition = Composition(),
                        englishEpoch = epoch,
                    )
                }
                is KeyboardAction.Pin -> {
                    val native = prepareEngine(token)
                    native.pin(op.candidate)
                    val comp = if (englishPrefix.isNotEmpty()) {
                        Composition(preedit = englishPrefix, candidates = native.suggestEnglish(englishPrefix, 16))
                    } else {
                        Composition()
                    }
                    Effect(englishComposition = comp, englishEpoch = epoch)
                }
                is KeyboardAction.Block -> {
                    val native = prepareEngine(token)
                    native.block(op.candidate)
                    val comp = if (englishPrefix.isNotEmpty()) {
                        Composition(preedit = englishPrefix, candidates = native.suggestEnglish(englishPrefix, 16))
                    } else {
                        Composition()
                    }
                    Effect(englishComposition = comp, englishEpoch = epoch)
                }
                KeyboardAction.Enter, is KeyboardAction.Cursor -> {
                    englishPrefix = ""
                    englishWordBroken = false
                    Effect(direct = op, englishComposition = Composition(), englishEpoch = epoch)
                }
                else -> Effect()
            }
        }
    }

    private inner class ChineseAction(private val action: KeyboardAction, private val native: SessionEngine) {
        fun apply(): Effect {
            var checkpoint = false
            if (action is KeyboardAction.Select && action.version != inputVersion) {
                return Effect(notice = "拼音已更新，请重新选词")
            }
            val selectedTop = preferredTopCandidate
            preferredTopCandidate = null
            when (val operation = action) {
                is KeyboardAction.Pinyin -> native.pinyin(operation.letter)
                is KeyboardAction.Digit -> {
                    checkpoint = operation.value == 0 && composition.active
                    if (checkpoint) native.checkpoint()
                    native.key(operation.value)
                }
                is KeyboardAction.Select -> {
                    val index = resolve(operation.candidate, operation.index)
                    if (index == null) {
                        preferredTopCandidate = selectedTop
                        return Effect(notice = "候选已更新，请重新选词")
                    }
                    native.checkpoint()
                    checkpoint = true
                    native.select(index)
                }
                is KeyboardAction.Lock -> {
                    if (operation.choice !in composition.pinyinChoices) return Effect()
                    native.lock(operation.choice)
                }
                is KeyboardAction.FocusSlot -> {
                    native.focusSlot(operation.index)
                }
                is KeyboardAction.Pin -> native.pin(operation.candidate)
                is KeyboardAction.Block -> native.block(operation.candidate)
                KeyboardAction.Backspace -> native.backspace()
                KeyboardAction.Clear -> native.clear()
                is KeyboardAction.Text -> {
                    if (operation.value == " ") {
                        return finishComposition(selectedTop)
                    }
                    val selection = finishComposition(selectedTop)
                    // A second absolute insertion could use the stale pre-commit cursor
                    // on async hosts. Keep the engine's learning record separate.
                    if (selection.commit != null && !operation.cursorInsidePair && !operation.verbatim &&
                        operation.value.length == 1 && operation.value[0] in "，。？！、：；…～“”") {
                        val suffix = if (operation.value == "。" && selection.commit.endsWithDecimalDigit()) "." else operation.value
                        return selection.copy(commit = selection.commit + suffix)
                    }
                    return selection.copy(direct = operation)
                }
                KeyboardAction.Enter -> {
                    if (engineMode == ChineseInputMode.QwertyQuanpin) return commitLetters()
                    return finishComposition(selectedTop)
                }
                is KeyboardAction.Cursor -> {
                    native.clear()
                    native.setContext(null)
                    return Effect(composition = Composition(), direct = operation)
                }
                else -> return Effect()
            }
            val snapshot = native.snapshot()
            if (engineMode == ChineseInputMode.QwertyQuanpin) {
                val length = snapshot.composition.preedit.count(Char::isLetter)
                if (action is KeyboardAction.Pinyin && length > typedLetters.length) typedLetters += action.letter
                if (action == KeyboardAction.Backspace) typedLetters = typedLetters.take(length)
            }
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

        // Never turn an unfinished pair or a prefix candidate into a literal or an implicit selection.
        fun mixed(value: String): Effect {
            val rejected = Effect(notice = "$value 未输入，补全后重选")
            val mode = engineMode ?: return rejected
            val top = preferredTopCandidate ?: composition.candidates.firstOrNull() ?: return rejected
            if (!composition.canMix(mode, top)) return rejected
            val result = finishComposition(top)
            if (!result.checkpoint || result.composition?.active != false || result.commit == null) {
                if (result.checkpoint) native.settle(false)
                preferredTopCandidate = top
                return rejected
            }
            // One guarded editor transaction. Only the engine's Chinese learning record may be saved.
            return result.copy(commit = result.commit + value, mixed = true)
        }

        fun finishComposition(preferredTop: Candidate? = preferredTopCandidate): Effect {
            preferredTopCandidate = null
            val index = if (preferredTop != null) {
                resolve(preferredTop) ?: return Effect(notice = "候选已更新，请重新选词")
            } else if (composition.candidates.isNotEmpty()) 0 else -1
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
            if (engineMode == ChineseInputMode.QwertyQuanpin) return commitLetters()
            native.clear()
            return Effect(Composition())
        }

        private fun commitLetters(): Effect {
            return Effect(Composition(), typedLetters, candidate = true)
        }

        private fun resolve(candidate: Candidate, index: Int = -1): Int? {
            val raw = composition.candidates
            if (raw.getOrNull(index) == candidate) return index
            return raw.indices.singleOrNull {
                val item = raw[it]
                item.text == candidate.text && item.pinyin == candidate.pinyin &&
                    item.consumedSyllables == candidate.consumedSyllables && item.consumedUnits == candidate.consumedUnits
            }
        }
    }

    private companion object {
        const val MAX_ROLLING_CONTEXT = 24
        val panelIds = setOf(
            Panels.Chinese,
            Panels.FullPinyin,
            Panels.English,
            Panels.Number,
            Panels.Symbols,
            Panels.Edit,
            Panels.Phrases,
        )
    }
}
