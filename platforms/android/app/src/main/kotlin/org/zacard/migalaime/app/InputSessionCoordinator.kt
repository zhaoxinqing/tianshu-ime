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
    private var engine: SessionEngine? = null
    private var engineGeneration = -1L
    private var engineSchemeRevision = -1L // worker only
    private var engineMode: ChineseInputMode? = null // worker only
    private var engineFuzzyFlags: Int = -1 // worker only
    private var composition = Composition()
    private var preferredTopCandidate: Candidate? = null // worker only
    private var englishPrefix = "" // worker only
    private var englishWordBroken = false // worker only
    private var workerEnglishEpoch = -1L // worker only
    private val englishEpoch = AtomicLong(0L)
    private var pendingEditorAction: Long? = null // worker only
    private val queuedOperations = ArrayDeque<() -> Unit>() // worker only
    @Volatile private var generation = 0L
    @Volatile private var desiredSchemeRevision = 0L
    @Volatile private var desiredMode = ChineseInputMode.T9Shuangpin
    @Volatile private var desiredFuzzyFlags = 0
    private var closed = false

    fun start(bridge: EditorActionBridge, schemeRevision: Long = 0, clipboardSnippet: String? = null) {
        generation++
        englishEpoch.incrementAndGet()
        compositionRevision.incrementAndGet()
        reranker?.cancelPending()
        val changedScheme = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        editor?.detach()
        editor = bridge
        panel = if (bridge.route.allowChinese) chinesePanel() else bridge.route.panel
        previousPanels.clear()
        val leftContext = if (bridge.route.allowChinese) bridge.readLeftContext() else null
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
            privateInput = bridge.route.privateInput,
            schemeHints = state.schemeHints.takeUnless { changedScheme },
            aiModelActive = allowAiVolatile,
            aiPromotedText = null,
            clipboardSuggestion = safeClip,
        )
        val bucketAllowed = bridge.route.allowChinese && bridge.route.allowLearning && !bridge.route.privateInput
        bucketAllowedVolatile = bucketAllowed
        publish()
        submit { token ->
            if (bridge.route.allowChinese) {
                val native = prepareEngine(token)
                native.setCodeBucketEnabled(bucketAllowed)
                pushEngineContext(native, leftContext.orEmpty())
            } else {
                engine?.setCodeBucketEnabled(false)
            }
            Effect()
        }
    }

    fun finish() {
        bucketAllowedVolatile = false
        val token = ++generation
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
        desiredMode = settings.chineseMode
        desiredFuzzyFlags = settings.fuzzyFlags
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
            invalidateComposition(clearContext = false)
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
        submit {
            val active = engine ?: return@submit Effect()
            if (composition.active) {
                active.refreshDictionary()
                Effect(composition = active.snapshot().composition)
            } else if (englishPrefix.isNotEmpty()) {
                active.refreshDictionary()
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
        val englishActive = panel == Panels.English && state.composition.active
        if (bridge.matches(connection) && bridge.selectionChanged(oldStart, oldEnd, start, end, composingStart, composingEnd, activeKeyboardSession = englishActive)) {
            invalidateComposition(clearContext = true)
        }
    }

    private fun invalidateComposition(clearContext: Boolean = false) {
        val token = ++generation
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
        submit {
            engine?.let { native ->
                native.clear()
                native.invalidateCodeBucketContext()
                if (clearContext) pushEngineContext(native, "")
                native.setCodeBucketEnabled(bucketAllowedVolatile)
            }
            preferredTopCandidate = null
            englishPrefix = ""
            englishWordBroken = false
            engineGeneration = token
            Effect(composition = Composition())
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
        return value.takeIf {
            deliverDirect(bridge, KeyboardAction.Text(it), dictated = true).also { committed ->
                if (committed) invalidateBucketAfterExternalEdit()
            }
        }
    }

    fun permitsVoice() = editor?.let { it.isCurrent() && !it.route.privateInput } == true

    fun voiceStatus(status: String, level: Int = 0, recording: Boolean = false, error: Boolean = false) {
        state = state.copy(voiceStatus = status, voiceLevel = level, voiceRecording = recording, voiceError = error)
        publish()
    }

    fun accept(action: KeyboardAction) {
        val bridge = editor?.takeIf { it.isCurrent() } ?: return
        when (action) {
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
                    if (deliverDirect(bridge, KeyboardAction.Text(snippet))) invalidateBucketAfterExternalEdit()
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
                invalidateBucketAfterExternalEdit()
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
                if (state.composition.active) return
                val text = action.text
                if (text.isEmpty() || text !in state.predictions) return
                val result = bridge.commit(text)
                if (result.blocked || result == EditorActionBridge.CommitResult.Unconfirmed) {
                    state = state.copy(predictions = emptyList(), aiPromotedText = null)
                    publish()
                    reportCommitIssue(result)
                    return
                }
                if (bridge.route.allowLearning && !bridge.route.privateInput) {
                    val nextCtx = (rollingContext + text).takeLast(MAX_ROLLING_CONTEXT)
                    rollingContext = nextCtx
                    submit { token ->
                        val native = prepareEngine(token)
                        pushEngineContext(native, nextCtx)
                        Effect(composition = Composition(), predictContext = nextCtx)
                    }
                } else {
                    rollingContext = ""
                    state = state.copy(predictions = emptyList(), aiPromotedText = null)
                    publish()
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
                if (!state.composition.active) {
                    // One-tap clear of post-commit predictions (`一键清空联想词`)
                    if (state.predictions.isNotEmpty() || state.aiPromotedText != null) {
                        compositionRevision.incrementAndGet()
                        reranker?.cancelPending()
                        state = state.copy(predictions = emptyList(), aiPromotedText = null)
                        publish()
                    }
                    return
                }
                submit { token -> ChineseAction(action, prepareEngine(token)).apply() }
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
                val allowEn = bridge.route.allowEnglishSuggestions
                val epochSnap = englishEpoch.get()
                submit { token ->
                    if (source == Panels.English) {
                        if (!allowEn) return@submit Effect(direct = action)
                        return@submit EnglishAction(action, token, epochSnap).apply()
                    }
                    englishPrefix = ""
                    englishWordBroken = false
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

    @Volatile private var bucketAllowedVolatile = false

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
            value.invalidateCodeBucketContext()
            value.setCodeBucketEnabled(bucketAllowedVolatile)
            composition = Composition()
            preferredTopCandidate = null
            englishPrefix = ""
            englishWordBroken = false
            engineGeneration = token
        }
        return value
    }

    private fun pushEngineContext(native: SessionEngine, context: String) {
        native.setContext(context.ifEmpty { null })
    }

    // Keep legacy context untouched; invalidate only the new ranking anchor.
    private fun invalidateBucketAfterExternalEdit() = submit {
        engine?.invalidateCodeBucketContext()
        Effect()
    }

    private fun submit(operation: (Long) -> Effect) {
        val token = generation
        val predictionRequest = predictionToken
        if (closed) return
        worker.execute {
            if (generation != token) return@execute
            if (pendingEditorAction != null && pendingEditorAction != token) {
                pendingEditorAction = null
                queuedOperations.clear()
                engineGeneration = -1L
            }
            if (pendingEditorAction == token) queuedOperations.addLast { runOperation(token, predictionRequest, operation) }
            else runOperation(token, predictionRequest, operation)
        }
    }

    private fun Effect.waitsForEditor() = candidate || direct == KeyboardAction.Backspace

    private fun runOperation(token: Long, predictionRequest: Any?, operation: (Long) -> Effect) {
        if (generation != token) return
        try {
            var effect = operation(token)
            if (!effect.candidate && (effect.direct != null || effect.englishReplace != null || effect.commit != null)) {
                engine?.invalidateCodeBucketContext()
            }
            val compRev = compositionRevision.incrementAndGet()
            val hints = engine?.schemeHints.takeIf { engineSchemeRevision == desiredSchemeRevision }

            // Nova #1/#2: Run Stage-2 AI rerank inside a 10 ms synchronous anti-flicker window
            // on the background decoder thread (zero UI block!), falling back to async if > 10 ms.
            val stage1Comp = effect.composition
            if (stage1Comp != null && stage1Comp.active && allowAiVolatile && reranker != null) {
                // For a partial commit, score the remaining input with the prefix about to be inserted.
                val ctxSnapshot = (rollingContextVolatile + effect.commit.orEmpty()).takeLast(MAX_ROLLING_CONTEXT)
                val syncOutcome = reranker.rerankWithSyncWindow(ctxSnapshot, stage1Comp, syncBudgetMs = 10L) { _, lateOutcome ->
                    // Enqueue behind this operation so the UI sees the base composition (and
                    // any partial commit) before receiving a late rerank for that composition.
                    worker.execute {
                        postToUi { applyLateAsyncRerank(token, compRev, stage1Comp.preedit, lateOutcome) }
                    }
                }
                if (syncOutcome != null && generation == token && compositionRevision.get() == compRev) {
                    val mergedComp = stage1Comp.copy(
                        candidates = syncOutcome.candidates,
                        pinyinChoices = syncOutcome.pinyinChoices,
                    )
                    if (!effect.candidate) preferredTopCandidate = syncOutcome.candidates.firstOrNull()
                    effect = effect.copy(
                        composition = mergedComp,
                        aiPromoted = syncOutcome.candidates.firstOrNull()?.text?.takeIf { syncOutcome.promoted },
                    )
                }
            } else if (stage1Comp != null && !stage1Comp.active && effect.direct == null &&
                predictionRequest != null && predictionRequest === predictionToken &&
                (effect.commit != null || effect.predictContext != null)
            ) {
                // Post-commit next-word predictions (Stage-1 lexicon/bigrams + Stage-2 local GPT-2 LM)!
                val nextCtx = effect.predictContext
                    ?: (rollingContextVolatile + effect.commit.orEmpty()).takeLast(MAX_ROLLING_CONTEXT)
                val seeds = engine?.predictNext(nextCtx, 10).orEmpty()
                if (seeds.isNotEmpty() && allowAiVolatile && reranker != null) {
                    val syncPred = reranker.predictWithSyncWindow(nextCtx, seeds, limit = 10, syncBudgetMs = 10L) { _, latePred ->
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
            if (effect.waitsForEditor()) pendingEditorAction = token
            if (!effect.candidate) stage1Comp?.let { composition = it }
            postToUi {
                val bridge = if (generation == token) editor?.takeIf { it.isCurrent() } else null
                if (bridge != null) {
                    if (hints != null && state.schemeHints != hints) {
                        state = state.copy(schemeHints = hints)
                        publish()
                    }
                    deliver(bridge, effect, stage1Comp, token, compRev, predictionRequest)
                } else if (effect.candidate) {
                    settleCommit(token, effect, stage1Comp, EditorActionBridge.CommitResult.Blocked)
                } else if (effect.direct == KeyboardAction.Backspace) {
                    settleEditorAction(token) {}
                }
            }
        } catch (_: Exception) {
            resetAfterError(token)
        } catch (_: LinkageError) {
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
        if (!state.settings.nextWordPredictionEnabled || !state.settings.neuralRerankEnabled) return
        state = state.copy(
            predictions = outcome.predictions,
            aiPromotedText = outcome.predictions.firstOrNull()?.takeIf { outcome.promoted },
            aiModelActive = isAiActiveFor(bridge),
        )
        publish()
    }

    private fun settleCommit(
        token: Long,
        effect: Effect,
        stage1Comp: Composition?,
        result: EditorActionBridge.CommitResult,
        learning: ConfirmedPhrase? = null,
    ) = settleEditorAction(token) {
        if (effect.checkpoint) engine?.settle(!result.blocked)
        if (!result.blocked && (result != EditorActionBridge.CommitResult.Confirmed ||
                !effect.checkpoint || effect.direct != null)) {
            engine?.invalidateCodeBucketContext()
        }
        if (result == EditorActionBridge.CommitResult.Confirmed || result == EditorActionBridge.CommitResult.Dispatched) {
            if (!effect.checkpoint) engine?.clear()
            stage1Comp?.let { composition = it }
            preferredTopCandidate = effect.composition?.takeIf { it.candidates != stage1Comp?.candidates }
                ?.candidates?.firstOrNull()
            // Queued keys must decode against both the committed context and the learned weight.
            if (learning != null) {
                try {
                    checkNotNull(engine).learn(learning)
                } catch (_: Exception) {
                    postToUi(reportEngineError)
                } catch (_: LinkageError) {
                    postToUi(reportEngineError)
                }
            }
        } else if (result == EditorActionBridge.CommitResult.Unconfirmed) {
            engine?.clear()
            composition = Composition()
        }
    }

    // Do not decode queued keys until the editor action has settled on the decoder thread.
    private fun settleEditorAction(token: Long, settle: () -> Unit) {
        if (closed) return
        worker.execute {
            if (pendingEditorAction != token) return@execute
            pendingEditorAction = null
            try {
                settle()
                while (pendingEditorAction == null && queuedOperations.isNotEmpty()) queuedOperations.removeFirst()()
            } catch (_: Exception) {
                resetAfterError(token)
            } catch (_: LinkageError) {
                resetAfterError(token)
            }
        }
    }

    private fun resetAfterError(token: Long) {
        pendingEditorAction = null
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
            state = state.copy(composition = Composition(), predictions = emptyList(), aiPromotedText = null)
            publish()
            reportEngineError()
        }
    }

    private fun deliver(
        bridge: EditorActionBridge,
        effect: Effect,
        stage1Comp: Composition?,
        token: Long,
        compRev: Long,
        predictionRequest: Any?,
    ) {
        if (effect.commit != null) {
            val result = if (effect.candidate) bridge.commitCandidate(effect.commit)
            else bridge.commit(effect.commit)
            if (editor !== bridge || generation != token) {
                if (effect.candidate) settleCommit(token, effect, stage1Comp, EditorActionBridge.CommitResult.Blocked)
                return
            }
            if (result.blocked) {
                if (effect.candidate) settleCommit(token, effect, stage1Comp, EditorActionBridge.CommitResult.Blocked)
                if (bridge.isCurrent()) reportCommitIssue(result)
                return
            }
            if (result == EditorActionBridge.CommitResult.Unconfirmed) {
                invalidateComposition()
                if (bridge.isCurrent()) reportCandidateRejected()
                return
            }
            if (bridge.route.allowLearning && !bridge.route.privateInput) {
                rollingContext = (rollingContext + effect.commit).takeLast(MAX_ROLLING_CONTEXT)
            } else {
                rollingContext = ""
            }
            if (effect.candidate) {
                // Capture UI-side confirmation and privacy before posting back to the engine worker.
                val learning = effect.learning.takeIf {
                    result == EditorActionBridge.CommitResult.Confirmed && bridge.route.allowLearning
                }
                settleCommit(token, effect, stage1Comp, result, learning)
            }
        }
        effect.composition?.let {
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
                predictions = nextPredictions,
                aiPromotedText = effect.aiPromoted.takeIf { showAiPromotion },
                aiModelActive = activeAi,
            )
            publish()
        }
        effect.englishReplace?.let { (prefix, selectedWord) ->
            if (panel == Panels.English && englishEpoch.get() == effect.englishEpoch) {
                val result = bridge.replaceEnglishPrefix(prefix, selectedWord)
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
                if (result == EditorActionBridge.CommitResult.Confirmed &&
                    bridge.route.allowLearning && !bridge.route.privateInput && selectedWord.length >= 2
                ) {
                    worker.execute {
                        try {
                            prepareEngine(token).learn(ConfirmedPhrase(selectedWord, "@en"))
                        } catch (_: Exception) {
                            postToUi(reportEngineError)
                        } catch (_: LinkageError) {
                            postToUi(reportEngineError)
                        }
                    }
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
            if (it == KeyboardAction.Backspace) {
                val context = rollingContext
                val editorStillCurrent = editor === bridge && bridge.isCurrent()
                settleEditorAction(token) {
                    if (bridge.route.allowChinese && generation == token && editorStillCurrent) {
                        engine?.let { native -> pushEngineContext(native, context) }
                    }
                }
            }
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
                                englishPrefix = probed
                                val cands = prepareEngine(tok).suggestEnglish(probed, 16)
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
            is KeyboardAction.Text -> {
                // Smart decimal point: typing Chinese '。' right after an ASCII digit (e.g. `3` + `。`) commits `.` (`3.14`)!
                val resolved = if (!dictated && action.value == "。" && !action.cursorInsidePair && bridge.endsWithAsciiDigit()) {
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
                bridge.backspace()
                if (bridge.route.allowChinese && bridge.route.allowLearning) {
                    // Read back the text when available: selected deletions and surrogate pairs
                    // need not remove exactly one UTF-16 code unit from the tracked context.
                    rollingContext = bridge.readLeftContext()?.takeLast(MAX_ROLLING_CONTEXT)
                        ?: rollingContext.dropLast(if (rollingContext.lastOrNull()?.isLowSurrogate() == true &&
                            rollingContext.getOrNull(rollingContext.length - 2)?.isHighSurrogate() == true) 2 else 1)
                } else {
                    rollingContext = ""
                }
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
        val learning: ConfirmedPhrase? = null,
        val candidate: Boolean = false,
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
                            englishPrefix += ch
                            val cands = prepareEngine(token).suggestEnglish(englishPrefix, 16)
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
                    val index = if (composition.candidates.getOrNull(operation.index) == operation.candidate) operation.index
                    else composition.candidates.indexOfFirst { it.sameWord(operation.candidate) }
                    if (index < 0) return Effect()
                    native.checkpoint()
                    checkpoint = true
                    native.select(index, correction = index != defaultCandidateIndex(selectedTop))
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
                    return finishComposition(selectedTop).copy(direct = operation)
                }
                KeyboardAction.Enter -> {
                    return finishComposition(selectedTop)
                }
                is KeyboardAction.Cursor -> {
                    native.clear()
                    pushEngineContext(native, "")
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

        fun finishComposition(preferredTop: Candidate? = preferredTopCandidate): Effect {
            preferredTopCandidate = null
            val index = defaultCandidateIndex(preferredTop)
            if (index >= 0) {
                native.checkpoint()
                native.select(index, correction = false)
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

        private fun defaultCandidateIndex(preferredTop: Candidate?): Int =
            preferredTop
                ?.let { top -> composition.candidates.indexOfFirst { it.sameWord(top) } }
                ?.takeIf { it >= 0 }
                ?: composition.candidates
                    .indexOfFirst { it.consumedSyllables == composition.syllableCount }
                    .takeIf { it >= 0 }
                ?: if (composition.candidates.isNotEmpty()) 0 else -1

        private fun Candidate.sameWord(other: Candidate) = text == other.text && pinyin == other.pinyin && consumedSyllables == other.consumedSyllables
    }

    private companion object {
        const val MAX_ROLLING_CONTEXT = 32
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
