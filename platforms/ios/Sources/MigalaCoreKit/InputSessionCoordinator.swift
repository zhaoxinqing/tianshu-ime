import Foundation

/// Platform-neutral abstraction over iOS `UITextDocumentProxy` (and unit test mock editors).
public protocol MigalaEditorClient: AnyObject {
    var route: EditorRoute { get }
    func documentContextBeforeInput() -> String?
    func documentContextAfterInput() -> String?
    func selectedText() -> String?
    func insertText(_ text: String)
    func deleteBackward()
    func adjustTextPosition(byCharacterOffset offset: Int)
    func performEdit(_ kind: EditKind)
}

/// Coordinates UI state, panel routing, `UITextDocumentProxy` commits, `MigalaCoreBridge` decoding,
/// Stage-2 neural reranking, post-commit predictions, and jump-free voice dictation commits.
public final class InputSessionCoordinator: @unchecked Sendable {
    private static let maxRollingContext = 48

    private let engineFactory: () -> MigalaCoreBridge?
    private let schemeProvider: () -> LocalAssetStore.LoadedScheme?
    private let reranker: NeuralRerankerSession?
    private let worker = DispatchQueue(label: "org.zacard.migalaime.session-engine", qos: .userInteractive)
    private let postToMain: (@escaping () -> Void) -> Void
    private let onRender: (String, KeyboardUiState) -> Void
    private let onVoiceTrigger: () -> Void

    private weak var editor: MigalaEditorClient?
    public private(set) var panel: String = MigalaPanels.chinese
    private var previousPanels: [String] = []
    public private(set) var state = KeyboardUiState()
    private var rollingContext: String = ""

    private var engine: MigalaCoreBridge?
    private var engineSchemeRevision: Int64 = -1
    private var engineMode: MigalaInputMode?
    private var engineFuzzyFlags: UInt32 = UInt32.max

    private var desiredSchemeRevision: Int64 = 0
    private var generation: Int64 = 0
    private var compositionRevision: Int64 = 0

    public init(
        engineFactory: @escaping () -> MigalaCoreBridge?,
        schemeProvider: @escaping () -> LocalAssetStore.LoadedScheme? = { nil },
        reranker: NeuralRerankerSession? = nil,
        postToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
        },
        onRender: @escaping (String, KeyboardUiState) -> Void,
        onVoiceTrigger: @escaping () -> Void = {}
    ) {
        self.engineFactory = engineFactory
        self.schemeProvider = schemeProvider
        self.reranker = reranker
        self.postToMain = postToMain
        self.onRender = onRender
        self.onVoiceTrigger = onVoiceTrigger
    }

    public func start(
        editor: MigalaEditorClient,
        schemeRevision: Int64 = 0,
        needsInputModeSwitchKey: Bool = false,
        clipboardSnippet: String? = nil
    ) {
        generation &+= 1
        compositionRevision &+= 1
        reranker?.cancelPending()

        let schemeChanged = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        self.editor = editor
        let route = editor.route
        panel = route.allowChinese ? state.settings.chineseMode.panelId : route.panel
        previousPanels.removeAll()

        let leftContext = route.allowChinese ? editor.documentContextBeforeInput() : nil
        if route.allowChinese && route.allowLearning && !route.privateInput, let leftContext {
            rollingContext = String(leftContext.suffix(Self.maxRollingContext))
        } else {
            rollingContext = ""
        }

        let aiActive = isAiActive(for: route)
        let safeClip = (!route.privateInput && route.allowLearning) ? clipboardSnippet : nil
        let hints = (schemeChanged || state.schemeHints == nil) ? schemeProvider()?.hints : state.schemeHints

        state.composition = Composition()
        state.predictions = []
        state.enterLabel = route.enterLabel
        state.allowChinese = route.allowChinese
        state.privateInput = route.privateInput
        state.needsInputModeSwitchKey = needsInputModeSwitchKey
        state.schemeHints = hints
        state.aiModelActive = aiActive
        state.aiPromotedText = nil
        state.clipboardSuggestion = safeClip
        publish()

        if route.allowChinese {
            let token = generation
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            let rev = desiredSchemeRevision
            worker.async { [weak self] in
                guard let self else { return }
                guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.clear()
                native.setContext(leftContext)
                _ = token
            }
        }
    }

    public func finish() {
        generation &+= 1
        compositionRevision &+= 1
        reranker?.cancelPending()
        rollingContext = ""
        editor = nil
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil
        state.clipboardSuggestion = nil
        state.voiceStatus = ""
        state.voiceSubtitle = ""
        state.voiceRecording = false
        state.voiceError = false
        state.voiceNeedsBootstrap = false
        publish()

        worker.async { [weak self] in
            self?.engine?.clear()
            self?.engine?.setContext(nil)
        }
    }

    public func applySettings(_ newSettings: KeyboardSettings) {
        let modeChanged = state.settings.chineseMode != newSettings.chineseMode
        let fuzzyChanged = state.settings.fuzzyFlags != newSettings.fuzzyFlags
        if !newSettings.neuralRerankEnabled {
            reranker?.cancelPending()
        }
        state.settings = newSettings
        state.aiModelActive = isAiActive(for: editor?.route)
        if !newSettings.neuralRerankEnabled {
            state.aiPromotedText = nil
        }

        if modeChanged && MigalaPanels.isChinese(panel) && (editor?.route.allowChinese ?? true) {
            panel = newSettings.chineseMode.panelId
            invalidateComposition(clearContext: false)
        } else {
            if modeChanged || fuzzyChanged {
                let rev = desiredSchemeRevision
                let mode = newSettings.chineseMode
                let fuzzy = newSettings.fuzzyFlags
                let compRev = nextCompositionRevision()
                let ctx = rollingContext
                let allowAi = state.aiModelActive
                worker.async { [weak self] in
                    guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                    if let snap = native.snapshot(), snap.composition.active {
                        self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi)
                    }
                }
            }
            publish()
        }
    }

    public func reloadScheme() {
        desiredSchemeRevision &+= 1
        state.schemeHints = schemeProvider()?.hints
        invalidateComposition(clearContext: false)
    }

    public func refreshUserDictionary() {
        let compRev = nextCompositionRevision()
        let ctx = rollingContext
        let allowAi = state.aiModelActive
        worker.async { [weak self] in
            guard let self, let native = self.engine else { return }
            native.refreshUserDictionary()
            if let snap = native.snapshot(), snap.composition.active {
                self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi)
            }
        }
    }

    public func textDidChangeExternally() {
        guard let editor else { return }
        if state.composition.active {
            // Keep active internal preedit unless selection jumped to a range
            if let sel = editor.selectedText(), !sel.isEmpty {
                invalidateComposition(clearContext: true)
            }
            return
        }
        if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
            let before = editor.documentContextBeforeInput() ?? ""
            rollingContext = String(before.suffix(Self.maxRollingContext))
        }
    }

    public var permitsVoice: Bool {
        guard let editor else { return false }
        return !editor.route.privateInput
    }

    public func updateVoiceUi(
        status: String,
        subtitle: String = "",
        engineBadge: String = "本地识别 · 不落盘",
        level: Int = 0,
        recording: Bool = false,
        error: Bool = false,
        needsBootstrap: Bool = false
    ) {
        state.voiceStatus = status
        state.voiceSubtitle = subtitle
        state.voiceEngineBadge = engineBadge
        state.voiceLevel = level
        state.voiceRecording = recording
        state.voiceError = error
        state.voiceNeedsBootstrap = needsBootstrap
        publish()
    }

    public func commitDictation(_ rawText: String, autoPunctuate: Bool = true) {
        guard let editor, !editor.route.privateInput else { return }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let finalString = autoPunctuate ? Self.punctuateDictation(trimmed) : trimmed
        commitTextDirectly(finalString, editor: editor, triggerPrediction: true)
    }

    public static func punctuateDictation(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return text }
        let terminalSet = Set("。？！.!?…，”’）】》:;：；")
        if terminalSet.contains(last) {
            return trimmed
        }
        let hasCJK = trimmed.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
        return trimmed + (hasCJK ? "。" : ". ")
    }

    // MARK: - Keyboard Action Dispatch

    public func accept(_ action: KeyboardAction) {
        guard let editor else { return }
        switch action {
        case .dismissClipboard:
            if state.clipboardSuggestion != nil {
                state.clipboardSuggestion = nil
                publish()
            }

        case .pasteClipboard:
            let snippet = state.clipboardSuggestion
            state.clipboardSuggestion = nil
            publish()
            if let snippet, !snippet.isEmpty, !editor.route.privateInput {
                commitTextDirectly(snippet, editor: editor, triggerPrediction: false)
            }

        case .editCommand(let kind):
            if MigalaPanels.isChinese(panel) && state.composition.active {
                invalidateComposition(clearContext: true)
            }
            rollingContext = ""
            editor.performEdit(kind)

        case .switchPanel(let targetPanel):
            switchToPanel(targetPanel)

        case .returnPanel:
            if let prev = previousPanels.popLast() {
                panel = MigalaPanels.isChinese(prev) ? state.settings.chineseMode.panelId : prev
                publish()
            } else if panel == MigalaPanels.number && !editor.route.privateInput {
                panel = editor.route.allowChinese ? state.settings.chineseMode.panelId : MigalaPanels.english
                publish()
            } else if (panel == MigalaPanels.edit || panel == MigalaPanels.phrases || panel == MigalaPanels.symbols) && editor.route.allowChinese {
                panel = state.settings.chineseMode.panelId
                publish()
            }

        case .togglePinyin:
            let nextMode = state.settings.chineseMode.next()
            var updated = state.settings
            updated.chineseMode = nextMode
            applySettings(updated)

        case .setMode(let mode):
            var updated = state.settings
            updated.chineseMode = mode
            applySettings(updated)

        case .setOneHanded(let mode):
            var updated = state.settings
            updated.oneHanded = mode
            applySettings(updated)

        case .voice:
            if !editor.route.privateInput {
                onVoiceTrigger()
            }

        case .selectPrediction(let word):
            guard !state.composition.active, !word.isEmpty else { return }
            state.predictions = []
            state.aiPromotedText = nil
            commitTextDirectly(word, editor: editor, triggerPrediction: true)

        case .clear:
            if state.composition.active {
                invalidateComposition(clearContext: false)
            } else if !state.predictions.isEmpty {
                state.predictions = []
                state.aiPromotedText = nil
                publish()
            }

        case .cursor(let delta):
            guard delta != 0 else { return }
            if state.composition.active {
                invalidateComposition(clearContext: true)
            }
            editor.adjustTextPosition(byCharacterOffset: delta)

        case .digit(let value):
            if MigalaPanels.isChinese(panel) && editor.route.allowChinese && state.settings.chineseMode != .qwertyQuanpin {
                guard let ch = String(value).first else { return }
                runEngineMutation { native in
                    native.inputKey(ch)
                }
            } else {
                commitTextDirectly(String(value), editor: editor, triggerPrediction: false)
            }

        case .pinyin(let letter):
            if panel == MigalaPanels.fullPinyin && editor.route.allowChinese {
                runEngineMutation { native in
                    native.inputPinyin(letter)
                }
            } else {
                commitTextDirectly(String(letter), editor: editor, triggerPrediction: false)
            }

        case .select(let index, _):
            guard state.composition.active else { return }
            runEngineMutation { native in
                native.selectCandidate(index)
            }

        case .lock(let choice):
            guard state.composition.active else { return }
            runEngineMutation { native in
                native.lockSyllable(slot: choice.slot, spelling: choice.spelling)
            }

        case .focusSlot(let index):
            guard state.composition.active else { return }
            runEngineMutation { native in
                native.focusSlot(index)
            }

        case .pin(let candidate):
            runEngineMutation { native in
                native.pin(word: candidate.text, pinyin: candidate.pinyin, value: !candidate.pinned)
            }

        case .block(let candidate):
            runEngineMutation { native in
                native.block(word: candidate.text, pinyin: candidate.pinyin, value: true)
            }

        case .backspace:
            if MigalaPanels.isChinese(panel) && state.composition.active {
                runEngineMutation { native in
                    native.backspace()
                }
            } else {
                state.predictions = []
                state.aiPromotedText = nil
                if !rollingContext.isEmpty {
                    rollingContext.removeLast()
                }
                editor.deleteBackward()
                publish()
            }

        case .enter:
            if MigalaPanels.isChinese(panel) && state.composition.active {
                // Dynamic Chinese Return (`确定`): commit raw ASCII letters in 26-key mode, or top candidate in T9!
                let rawPreedit = state.composition.preedit
                let topCandidate = state.composition.candidates.first?.text
                let commitRaw = panel == MigalaPanels.fullPinyin
                    ? rawPreedit.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: " ", with: "")
                    : (topCandidate ?? rawPreedit)
                invalidateComposition(clearContext: false)
                if !commitRaw.isEmpty {
                    commitTextDirectly(commitRaw, editor: editor, triggerPrediction: false)
                }
            } else {
                state.predictions = []
                state.aiPromotedText = nil
                rollingContext = ""
                editor.insertText("\n")
                publish()
            }

        case .text(let value, let cursorInsidePair):
            if MigalaPanels.isChinese(panel) && state.composition.active {
                if value == " " {
                    // Spacebar commits top candidate when composing!
                    if !state.composition.candidates.isEmpty {
                        runEngineMutation { native in
                            native.selectCandidate(0)
                        }
                        return
                    } else {
                        invalidateComposition(clearContext: false)
                    }
                } else {
                    // Punctuation while composing commits top candidate first, then inserts punctuation!
                    let topText = state.composition.candidates.first?.text
                    invalidateComposition(clearContext: false)
                    if let topText, !topText.isEmpty {
                        commitTextDirectly(topText, editor: editor, triggerPrediction: false)
                    }
                }
            }
            commitTextDirectly(value, editor: editor, cursorInsidePair: cursorInsidePair, triggerPrediction: false)

        case .openSettings, .nextInputMode, .dismissKeyboard, .voiceDown, .voiceHold, .voiceRelease, .voiceCancel, .voiceBootstrap:
            break
        }
    }

    // MARK: - Internal Engine & Prediction Pipeline

    private func switchToPanel(_ target: String) {
        guard let editor else { return }
        let resolved = (MigalaPanels.isChinese(target) && editor.route.allowChinese)
            ? state.settings.chineseMode.panelId
            : target
        guard resolved != panel else { return }
        if state.composition.active {
            invalidateComposition(clearContext: false)
        }
        previousPanels.append(panel)
        if previousPanels.count > 6 {
            previousPanels.removeFirst()
        }
        panel = resolved
        publish()
    }

    private func invalidateComposition(clearContext: Bool) {
        generation &+= 1
        _ = nextCompositionRevision()
        reranker?.cancelPending()
        if clearContext {
            rollingContext = ""
        }
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil
        publish()

        worker.async { [weak self] in
            self?.engine?.clear()
            if clearContext {
                self?.engine?.setContext(nil)
            }
        }
    }

    private func commitTextDirectly(
        _ value: String,
        editor: MigalaEditorClient,
        cursorInsidePair: Bool = false,
        triggerPrediction: Bool
    ) {
        editor.insertText(value)
        if cursorInsidePair && value.count >= 2 {
            editor.adjustTextPosition(byCharacterOffset: -(value.count / 2))
        }
        state.predictions = []
        state.aiPromotedText = nil

        if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput && !cursorInsidePair {
            rollingContext = String((rollingContext + value).suffix(Self.maxRollingContext))
            let ctxSnapshot = rollingContext
            let rev = desiredSchemeRevision
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            let allowAi = state.aiModelActive
            let compRev = nextCompositionRevision()

            worker.async { [weak self] in
                guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.setContext(ctxSnapshot)
                guard triggerPrediction else { return }
                let seeds = native.stage1Predictions(context: ctxSnapshot, limit: 10)
                guard !seeds.isEmpty else { return }
                var finalPreds = seeds
                var promotedText: String?
                if allowAi, let syncOut = self.reranker?.predictWithSyncWindow(
                    committedContext: ctxSnapshot,
                    seeds: seeds,
                    limit: 10,
                    syncBudgetMs: 10,
                    onAsyncLate: { [weak self] _, lateOut in
                        self?.postToMain {
                            guard let self, self.compositionRevision == compRev, !self.state.composition.active else { return }
                            self.state.predictions = lateOut.predictions
                            self.state.aiPromotedText = lateOut.promoted ? lateOut.predictions.first : nil
                            self.publish()
                        }
                    }
                ) {
                    finalPreds = syncOut.predictions
                    promotedText = syncOut.promoted ? syncOut.predictions.first : nil
                }
                self.postToMain {
                    guard self.compositionRevision == compRev, !self.state.composition.active else { return }
                    self.state.predictions = finalPreds
                    self.state.aiPromotedText = promotedText
                    self.publish()
                }
            }
        }
        publish()
    }

    private func runEngineMutation(_ block: @escaping (MigalaCoreBridge) -> Bool) {
        let rev = desiredSchemeRevision
        let mode = state.settings.chineseMode
        let fuzzy = state.settings.fuzzyFlags
        let compRev = nextCompositionRevision()
        let ctx = rollingContext
        let allowAi = state.aiModelActive

        worker.async { [weak self] in
            guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
            _ = block(native)
            guard let snap = native.snapshot() else { return }
            self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi)
        }
    }

    private func deliverSnapshotFromWorker(
        _ snap: MigalaEngineSnapshot,
        compRev: Int64,
        context: String,
        allowAi: Bool
    ) {
        var effectiveComp = snap.composition
        var promotedText: String?
        var nextContext = context
        if let committed = snap.committedText, !committed.isEmpty {
            nextContext = String((nextContext + committed).suffix(Self.maxRollingContext))
            engine?.setContext(nextContext)
        }

        if effectiveComp.active && allowAi && !nextContext.isEmpty {
            if let syncRerank = reranker?.rerankWithSyncWindow(
                committedContext: nextContext,
                composition: effectiveComp,
                syncBudgetMs: 10,
                onAsyncLate: { [weak self] _, late in
                    self?.postToMain {
                        guard let self, self.compositionRevision == compRev, self.state.composition.active else { return }
                        self.state.composition = Composition(
                            preedit: self.state.composition.preedit,
                            digits: self.state.composition.digits,
                            locks: self.state.composition.locks,
                            candidates: late.candidates,
                            pinyinChoices: late.pinyinChoices,
                            syllableCount: self.state.composition.syllableCount,
                            boundaries: self.state.composition.boundaries,
                            focusSlot: self.state.composition.focusSlot
                        )
                        self.state.aiPromotedText = late.promoted ? late.candidates.first?.text : nil
                        self.publish()
                    }
                }
            ) {
                effectiveComp = Composition(
                    preedit: effectiveComp.preedit,
                    digits: effectiveComp.digits,
                    locks: effectiveComp.locks,
                    candidates: syncRerank.candidates,
                    pinyinChoices: syncRerank.pinyinChoices,
                    syllableCount: effectiveComp.syllableCount,
                    boundaries: effectiveComp.boundaries,
                    focusSlot: effectiveComp.focusSlot
                )
                promotedText = syncRerank.promoted ? syncRerank.candidates.first?.text : nil
            }
        }

        var postCommitPredictions: [String] = []
        if !effectiveComp.active, let committed = snap.committedText, !committed.isEmpty, !nextContext.isEmpty {
            let hasCJK = committed.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            if hasCJK, let native = engine {
                let seeds = native.stage1Predictions(context: nextContext, limit: 10)
                postCommitPredictions = seeds
                if allowAi && !seeds.isEmpty, let syncPred = reranker?.predictWithSyncWindow(
                    committedContext: nextContext,
                    seeds: seeds,
                    limit: 10,
                    syncBudgetMs: 10,
                    onAsyncLate: { [weak self] _, latePred in
                        self?.postToMain {
                            guard let self, self.compositionRevision == compRev, !self.state.composition.active else { return }
                            self.state.predictions = latePred.predictions
                            self.state.aiPromotedText = latePred.promoted ? latePred.predictions.first : nil
                            self.publish()
                        }
                    }
                ) {
                    postCommitPredictions = syncPred.predictions
                    promotedText = syncPred.promoted ? syncPred.predictions.first : nil
                }
            }
        }

        let committedToInsert = snap.committedText
        postToMain { [weak self] in
            guard let self, self.compositionRevision == compRev else { return }
            if let committedToInsert, !committedToInsert.isEmpty, let editor = self.editor {
                editor.insertText(committedToInsert)
                if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
                    self.rollingContext = String((self.rollingContext + committedToInsert).suffix(Self.maxRollingContext))
                }
            }
            self.state.composition = effectiveComp
            self.state.predictions = effectiveComp.active ? [] : postCommitPredictions
            self.state.aiPromotedText = promotedText
            self.publish()
        }
    }

    private func prepareEngineOnWorker(schemeRevision: Int64, mode: MigalaInputMode, fuzzy: UInt32) -> MigalaCoreBridge? {
        if engine == nil || engineSchemeRevision != schemeRevision {
            engine?.close()
            engine = engineFactory()
            engineSchemeRevision = schemeRevision
            engineMode = nil
            engineFuzzyFlags = UInt32.max
        }
        guard let native = engine else { return nil }
        if engineMode != mode {
            native.setMode(mode)
            engineMode = mode
        }
        if engineFuzzyFlags != fuzzy {
            native.setFuzzy(fuzzy)
            engineFuzzyFlags = fuzzy
        }
        return native
    }

    private func isAiActive(for route: EditorRoute?) -> Bool {
        guard state.settings.neuralRerankEnabled, reranker?.isModelReady() == true else {
            return false
        }
        guard let route else { return true }
        return route.allowChinese && route.allowLearning && !route.privateInput
    }

    private func nextCompositionRevision() -> Int64 {
        compositionRevision &+= 1
        reranker?.cancelPending()
        return compositionRevision
    }

    private func publish() {
        onRender(panel, state)
    }
}
