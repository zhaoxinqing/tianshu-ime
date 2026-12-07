import Foundation

/// Platform-neutral abstraction over iOS `UITextDocumentProxy` (and unit test mock editors).
public protocol MigalaEditorClient: AnyObject {
    var route: EditorRoute { get }
    var documentIdentifier: UUID? { get }
    func documentContextBeforeInput() -> String?
    func documentContextAfterInput() -> String?
    func selectedText() -> String?
    func insertText(_ text: String)
    func deleteBackward()
    func adjustTextPosition(byCharacterOffset offset: Int)
    func performEdit(_ kind: EditKind)
}

public extension MigalaEditorClient {
    var documentIdentifier: UUID? { nil }
}

private struct PendingEditorCommit {
    let revision: Int64
    let anchor: EditorAnchor
    let mayLearn: Bool
}

private struct EditorAnchor: Equatable {
    let document: UUID?
    let before: String?
    let after: String?
    let selection: String?

    init(_ editor: MigalaEditorClient, readContext: Bool) {
        document = editor.documentIdentifier
        before = readContext ? editor.documentContextBeforeInput() : nil
        after = readContext ? editor.documentContextAfterInput() : nil
        selection = readContext ? editor.selectedText() : nil
    }

    func confirmsInsertion(_ text: String, observed: EditorAnchor) -> Bool {
        guard document == observed.document,
              let before, let actual = observed.before,
              observed.selection?.isEmpty != false else { return false }
        let expected = before + text
        // The proxy can return a sliding (shorter) context window. Never infer a write
        // from an unchanged suffix, an unreadable context or only part of the insert.
        return actual != before && actual.count >= before.count && actual.hasSuffix(text)
            && expected.hasSuffix(actual) && observed.after == after
    }
}

protocol InputSessionReranking: Sendable {
    func isModelReady() -> Bool
    func cancelPending()
    func rerankWithSyncWindow(
        committedContext: String,
        composition: Composition,
        syncBudgetMs: Int,
        onAsyncLate: @escaping @Sendable (Int64, NeuralRerankerSession.RerankOutcome) -> Void
    ) -> NeuralRerankerSession.RerankOutcome?
    func predictWithSyncWindow(
        committedContext: String,
        seeds: [String],
        limit: Int,
        syncBudgetMs: Int,
        onAsyncLate: @escaping @Sendable (Int64, NeuralRerankerSession.PredictionOutcome) -> Void
    ) -> NeuralRerankerSession.PredictionOutcome?
}

extension NeuralRerankerSession: InputSessionReranking {}

/// Coordinates UI state, panel routing, `UITextDocumentProxy` commits, `MigalaCoreBridge` decoding,
/// Stage-2 neural reranking, post-commit predictions, and jump-free voice dictation commits.
public final class InputSessionCoordinator: @unchecked Sendable {
    private static let maxRollingContext = 48

    private let engineFactory: () -> MigalaCoreBridge?
    private let schemeProvider: () -> LocalAssetStore.LoadedScheme?
    private let reranker: (any InputSessionReranking)?
    private let worker = DispatchQueue(label: "org.zacard.migalaime.session-engine", qos: .userInteractive)
    private let postToMain: (@escaping () -> Void) -> Void
    private let onRender: (String, KeyboardUiState) -> Void
    private let onVoiceTrigger: () -> Void

    private weak var editor: MigalaEditorClient?
    public private(set) var panel: String = MigalaPanels.chinese
    private var previousPanels: [String] = []
    public private(set) var state = KeyboardUiState()
    private var rollingContext: String = ""
    private var englishPrefix: String = ""

    private var engine: MigalaCoreBridge?
    private var engineSchemeRevision: Int64 = -1
    private var engineMode: MigalaInputMode?
    private var engineFuzzyFlags: UInt32 = UInt32.max
    private var rawEngineCandidates: [Candidate] = [] // worker queue only

    private var desiredSchemeRevision: Int64 = 0
    private var compositionRevision: Int64 = 0
    // Main-side transaction: keep later keys behind a candidate until its edit settles.
    private var pendingCommit: PendingEditorCommit?
    private var queuedActions: [KeyboardAction] = []
    private var insertingCandidate = false
    private var hasUnconfirmedPrefix = false
    private var confirmedPrefixAnchor: EditorAnchor?
    // Main queue only. This is independent of legacy rolling context, which can be speculative.
    private var codeBucketAnchor: EditorAnchor?
    private var codeBucketSnapshotNeedsRefresh = false
    // A preference change invalidates pending predictions without disrupting composition or commits.
    private var predictionRevision: Int64 = 0

    private var predictionRequest: Int64? {
        state.settings.nextWordPredictionEnabled ? predictionRevision : nil
    }

    public convenience init(
        engineFactory: @escaping () -> MigalaCoreBridge?,
        schemeProvider: @escaping () -> LocalAssetStore.LoadedScheme? = { nil },
        reranker: NeuralRerankerSession? = nil,
        postToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
        },
        onRender: @escaping (String, KeyboardUiState) -> Void,
        onVoiceTrigger: @escaping () -> Void = {}
    ) {
        self.init(
            engineFactory: engineFactory,
            schemeProvider: schemeProvider,
            sessionReranker: reranker,
            postToMain: postToMain,
            onRender: onRender,
            onVoiceTrigger: onVoiceTrigger
        )
    }

    init(
        engineFactory: @escaping () -> MigalaCoreBridge?,
        schemeProvider: @escaping () -> LocalAssetStore.LoadedScheme? = { nil },
        sessionReranker: (any InputSessionReranking)?,
        postToMain: @escaping (@escaping () -> Void) -> Void,
        onRender: @escaping (String, KeyboardUiState) -> Void,
        onVoiceTrigger: @escaping () -> Void = {}
    ) {
        self.engineFactory = engineFactory
        self.schemeProvider = schemeProvider
        self.reranker = sessionReranker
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
        cancelPendingCommit()
        hasUnconfirmedPrefix = false
        confirmedPrefixAnchor = nil
        compositionRevision &+= 1
        reranker?.cancelPending()

        let schemeChanged = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        self.editor = editor
        let route = editor.route
        panel = route.allowChinese ? state.settings.chineseMode.panelId : route.panel
        previousPanels.removeAll()

        let anchor = route.allowChinese && route.allowLearning && !route.privateInput
            ? EditorAnchor(editor, readContext: true) : nil
        let leftContext = anchor?.before.map { String($0.suffix(Self.maxRollingContext)) }
        let bucketAnchor = anchor.flatMap { Self.trustedBucketAnchor($0) }
        codeBucketAnchor = bucketAnchor
        codeBucketSnapshotNeedsRefresh = false
        rollingContext = leftContext ?? ""

        let aiActive = isAiActive(for: route)
        let safeClip = (!route.privateInput && route.allowLearning) ? clipboardSnippet : nil
        let hints = (schemeChanged || state.schemeHints == nil) ? schemeProvider()?.hints : state.schemeHints

        state.composition = Composition()
        state.predictions = []
        englishPrefix = ""
        state.enterLabel = route.enterLabel
        state.allowChinese = route.allowChinese
        state.privateInput = route.privateInput
        state.needsInputModeSwitchKey = needsInputModeSwitchKey
        state.schemeHints = hints
        state.aiModelActive = aiActive
        state.aiPromotedText = nil
        state.clipboardSuggestion = safeClip

        if route.allowChinese || route.allowEnglishSuggestions {
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            let rev = desiredSchemeRevision
            worker.async { [weak self] in
                guard let self else { return }
                guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.clear()
                self.rawEngineCandidates = []
                native.setCodeBucketEnabled(bucketAnchor != nil)
                native.setContext(leftContext)
            }
        } else {
            worker.async { [weak self] in self?.engine?.setCodeBucketEnabled(false) }
        }
        publish()
    }

    public func finish() {
        codeBucketAnchor = nil
        codeBucketSnapshotNeedsRefresh = false
        cancelPendingCommit()
        hasUnconfirmedPrefix = false
        confirmedPrefixAnchor = nil
        compositionRevision &+= 1
        reranker?.cancelPending()
        rollingContext = ""
        englishPrefix = ""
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
            self?.rawEngineCandidates = []
            self?.engine?.clear()
            self?.engine?.setCodeBucketEnabled(false)
            self?.engine?.setContext(nil)
        }
    }

    public func applySettings(_ newSettings: KeyboardSettings) {
        let bucketAnchorExpired = validateCodeBucketAnchor()
        let modeChanged = state.settings.chineseMode != newSettings.chineseMode
        let fuzzyChanged = state.settings.fuzzyFlags != newSettings.fuzzyFlags
        if !newSettings.neuralRerankEnabled {
            reranker?.cancelPending()
        }
        if state.settings.nextWordPredictionEnabled != newSettings.nextWordPredictionEnabled {
            predictionRevision &+= 1
            if !newSettings.nextWordPredictionEnabled {
                state.predictions = []
                if !state.composition.active { state.aiPromotedText = nil }
            }
        }
        state.settings = newSettings
        state.aiModelActive = isAiActive(for: editor?.route)
        if !newSettings.neuralRerankEnabled {
            state.aiPromotedText = nil
        }

        if fuzzyChanged && pendingCommit != nil {
            invalidateComposition(clearContext: true)
        }
        if modeChanged && MigalaPanels.isChinese(panel) && (editor?.route.allowChinese ?? true) {
            panel = newSettings.chineseMode.panelId
            invalidateComposition(clearContext: false)
        } else {
            if modeChanged || fuzzyChanged || (bucketAnchorExpired && state.composition.active && pendingCommit == nil) {
                let rev = desiredSchemeRevision
                let mode = newSettings.chineseMode
                let fuzzy = newSettings.fuzzyFlags
                let compRev = nextCompositionRevision()
                let ctx = rollingContext
                let allowAi = state.aiModelActive
                let bucketAnchor = codeBucketAnchor
                worker.async { [weak self] in
                    guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                    if let snap = native.snapshot(), snap.composition.active {
                        self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi, bucketAnchor: bucketAnchor)
                    }
                }
            }
            publish()
        }
    }

    public func reloadScheme() {
        dropCodeBucketAnchor()
        desiredSchemeRevision &+= 1
        state.schemeHints = schemeProvider()?.hints
        invalidateComposition(clearContext: false)
    }

    public func refreshUserDictionary() {
        validateCodeBucketAnchor()
        if !englishPrefix.isEmpty && panel == MigalaPanels.english {
            worker.async { [weak self] in
                self?.engine?.refreshUserDictionary()
            }
            refreshEnglishSuggestions()
            return
        }
        let compRev = nextCompositionRevision()
        let ctx = rollingContext
        let allowAi = state.aiModelActive
        let bucketAnchor = codeBucketAnchor
        worker.async { [weak self] in
            guard let self, let native = self.engine else { return }
            native.refreshUserDictionary()
            if let snap = native.snapshot(), snap.composition.active {
                self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi, bucketAnchor: bucketAnchor)
            }
        }
    }

    public func textDidChangeExternally() {
        guard let editor else { return }
        // UIKit may notify synchronously for our own edit. Its result is checked by readback.
        if insertingCandidate { return }
        let bucketAnchorExpired = validateCodeBucketAnchor()
        if let pendingCommit {
            let allowed = permitsLearning(in: editor)
            if allowed == pendingCommit.mayLearn, EditorAnchor(editor, readContext: allowed) == pendingCommit.anchor {
                return
            }
            invalidateComposition(clearContext: true)
        }
        if let confirmedPrefixAnchor,
           EditorAnchor(editor, readContext: permitsLearning(in: editor)) != confirmedPrefixAnchor {
            invalidateComposition(clearContext: true)
        }
        if !englishPrefix.isEmpty {
            if let sel = editor.selectedText(), !sel.isEmpty {
                clearEnglishComposition(publishNow: true)
                return
            }
            if let before = editor.documentContextBeforeInput(), !before.hasSuffix(englishPrefix) {
                clearEnglishComposition(publishNow: true)
            }
            return
        }
        if state.composition.active {
            // Keep active internal preedit unless selection jumped to a range
            if let sel = editor.selectedText(), !sel.isEmpty {
                invalidateComposition(clearContext: true)
            } else if bucketAnchorExpired {
                // Preserve preedit, but do not leave an old calibrated default on screen.
                runEngineMutation { _ in true }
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

    public func commitDictation(_ rawText: String) {
        guard let editor, !editor.route.privateInput else { return }
        let text = Self.dictationTextForCommit(rawText)
        guard !text.isEmpty else { return }
        if !englishPrefix.isEmpty {
            clearEnglishComposition(publishNow: false)
        }
        commitTextDirectly(text, editor: editor, triggerPrediction: true)
    }

    private static let sentencePeriods = Set("。．.｡")
    private static let dottedInitialism = #"(?:^|[^\p{L}\p{N}])(?:[A-Za-z]\.){2,}$"#
    private static let commonDottedAbbreviation = #"(?i)(?:^|[^\p{L}\p{N}])(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc|Ph\.D)\.$"#

    public static func dictationTextForCommit(_ rawText: String) -> String {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = text.last, sentencePeriods.contains(last),
           text.dropLast().last.map({ !sentencePeriods.contains($0) }) ?? true {
            // Keep common abbreviations and runs of periods such as an ellipsis.
            if last != "." || (text.range(of: dottedInitialism, options: .regularExpression) == nil
                && text.range(of: commonDottedAbbreviation, options: .regularExpression) == nil) {
                text.removeLast()
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Keyboard Action Dispatch

    public func accept(_ action: KeyboardAction) {
        guard let editor else { return }
        validateCodeBucketAnchor()
        if pendingCommit != nil {
            switch action {
            case .clear, .cursor, .editCommand, .switchPanel, .returnPanel, .togglePinyin, .setMode:
                invalidateComposition(clearContext: false)
            case .select:
                // A second tap still targets the old list, not the next composition.
                return
            default:
                queuedActions.append(action)
                return
            }
        }
        if codeBucketSnapshotNeedsRefresh && state.composition.active && MigalaPanels.isChinese(panel) {
            switch action {
            case .select, .enter, .text:
                // Do not commit a default or tap from a list ranked for a different caret.
                runEngineMutation { _ in true }
                return
            default: break
            }
        }
        switch action {
        case .dismissClipboard:
            if state.clipboardSuggestion != nil {
                state.clipboardSuggestion = nil
                publish()
            }

        case .pasteClipboard:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            let snippet = state.clipboardSuggestion
            state.clipboardSuggestion = nil
            publish()
            if let snippet, !snippet.isEmpty, !editor.route.privateInput {
                commitTextDirectly(snippet, editor: editor, triggerPrediction: false)
            }

        case .editCommand(let kind):
            dropCodeBucketAnchor()
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            } else if MigalaPanels.isChinese(panel) && state.composition.active {
                invalidateComposition(clearContext: true)
            }
            rollingContext = ""
            editor.performEdit(kind)
            publish()

        case .switchPanel(let targetPanel):
            switchToPanel(targetPanel)

        case .returnPanel:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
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
            guard !state.composition.active, state.predictions.contains(word) else { return }
            state.predictions = []
            state.aiPromotedText = nil
            commitTextDirectly(word, editor: editor, triggerPrediction: true)

        case .clear:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: true)
            } else if state.composition.active {
                invalidateComposition(clearContext: false)
            } else if !state.predictions.isEmpty {
                state.predictions = []
                state.aiPromotedText = nil
                publish()
            }

        case .cursor(let delta):
            guard delta != 0 else { return }
            dropCodeBucketAnchor()
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: true)
            } else if state.composition.active {
                invalidateComposition(clearContext: true)
            }
            editor.adjustTextPosition(byCharacterOffset: delta)

        case .digit(let value):
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if MigalaPanels.isChinese(panel) && editor.route.allowChinese && state.settings.chineseMode != .qwertyQuanpin {
                guard let ch = String(value).first else { return }
                let canCommit = value == 0 || value == 1
                runEngineMutation(commitEditor: canCommit ? editor : nil) { native in
                    native.inputKeyDeferred(ch)
                }
            } else {
                commitTextDirectly(String(value), editor: editor, triggerPrediction: false)
            }

        case .pinyin(let letter):
            if panel == MigalaPanels.fullPinyin && editor.route.allowChinese {
                runEngineMutation(commitEditor: letter == " " ? editor : nil) { native in
                    native.inputPinyin(letter)
                }
            } else {
                commitTextDirectly(String(letter), editor: editor, triggerPrediction: false)
            }

        case .select(let index, let candidate):
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                selectEnglishCandidate(index: index, fallback: candidate, editor: editor)
                return
            }
            guard state.composition.active else { return }
            selectChineseCandidate(index: index, candidate: candidate, editor: editor)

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
            guard permitsLearning(in: editor) else { return }
            runEngineMutation { native in
                native.pin(word: candidate.text, pinyin: candidate.pinyin, value: !candidate.pinned)
            }

        case .block(let candidate):
            guard permitsLearning(in: editor) else { return }
            runEngineMutation { native in
                native.block(word: candidate.text, pinyin: candidate.pinyin, value: true)
            }

        case .backspace:
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                dropCodeBucketAnchor()
                englishPrefix.removeLast()
                state.predictions = []
                state.aiPromotedText = nil
                if !rollingContext.isEmpty {
                    rollingContext.removeLast()
                }
                editor.deleteBackward()
                if englishPrefix.isEmpty {
                    _ = nextCompositionRevision()
                    state.composition = Composition()
                    publish()
                } else {
                    refreshEnglishSuggestions()
                }
                return
            }
            if MigalaPanels.isChinese(panel) && state.composition.active {
                runEngineMutation { native in
                    native.backspace()
                }
            } else {
                predictionRevision &+= 1
                state.predictions = []
                state.aiPromotedText = nil
                let previousContext = rollingContext
                let document = editor.documentIdentifier
                dropCodeBucketAnchor()
                editor.deleteBackward()
                if editor.route.allowChinese && permitsLearning(in: editor) {
                    // A selected range need not remove one character immediately before the caret.
                    let observed = EditorAnchor(editor, readContext: true)
                    rollingContext = observed.before.map { String($0.suffix(Self.maxRollingContext)) }
                        ?? String(previousContext.dropLast())
                    if self.editor === editor, observed.document == document {
                        codeBucketAnchor = Self.trustedBucketAnchor(observed)
                        codeBucketSnapshotNeedsRefresh = false
                    }
                } else {
                    rollingContext = ""
                }
                if editor.route.allowChinese {
                    let bucketEnabled = codeBucketAnchor != nil
                    let context = rollingContext
                    let rev = desiredSchemeRevision
                    let mode = state.settings.chineseMode
                    let fuzzy = state.settings.fuzzyFlags
                    // The editor deletion is synchronous; queue its new context before the next key.
                    worker.async { [weak self] in
                        let native = self?.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy)
                        native?.setCodeBucketEnabled(bucketEnabled)
                        native?.setContext(context.isEmpty ? nil : context)
                    }
                }
                publish()
            }

        case .enter:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if MigalaPanels.isChinese(panel) && state.composition.active {
                // Dynamic Chinese Return (`确定`): commit raw ASCII letters in 26-key mode, or top candidate in T9!
                if panel != MigalaPanels.fullPinyin, let candidate = state.composition.candidates.first {
                    selectChineseCandidate(index: 0, candidate: candidate, editor: editor)
                    return
                }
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
                dropCodeBucketAnchor()
                editor.insertText("\n")
                publish()
            }

        case .text(let value, let cursorInsidePair):
            if MigalaPanels.isChinese(panel) && state.composition.active {
                if value == " " {
                    // Spacebar commits top visible candidate (respecting AI reranker order) when composing!
                    if let topCand = state.composition.candidates.first {
                        selectChineseCandidate(index: 0, candidate: topCand, editor: editor)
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
            } else if isEnglishSuggestEligible && !cursorInsidePair && value.count == 1, let ch = value.first {
                let isWordChar = Self.isAsciiEnglishLetter(ch)
                    || (ch == "'" && !englishPrefix.isEmpty && !englishPrefix.hasSuffix("'"))
                if isWordChar {
                    handleEnglishWordChar(ch, rawText: value, editor: editor)
                    return
                }
            }
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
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
        if !englishPrefix.isEmpty {
            clearEnglishComposition(publishNow: false)
        } else if state.composition.active {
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
        let mustRestoreContext = pendingCommit != nil || confirmedPrefixAnchor != nil || hasUnconfirmedPrefix
        if clearContext || mustRestoreContext { dropCodeBucketAnchor() }
        codeBucketSnapshotNeedsRefresh = false
        cancelPendingCommit()
        hasUnconfirmedPrefix = false
        confirmedPrefixAnchor = nil
        _ = nextCompositionRevision()
        englishPrefix = ""
        if clearContext {
            rollingContext = ""
        }
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil
        publish()

        let context = editor.map { permitsLearning(in: $0) } == true ? rollingContext : ""
        worker.async { [weak self] in
            self?.rawEngineCandidates = []
            self?.engine?.clear()
            if clearContext || mustRestoreContext {
                // Deferred native selection may already have advanced its context. Restore the editor's context.
                self?.engine?.setContext(context.isEmpty ? nil : context)
            }
        }
    }

    // MARK: - Offline English Word Prediction & Completion

    private static func isAsciiEnglishLetter(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
    }

    private var isEnglishSuggestEligible: Bool {
        guard let route = editor?.route else { return false }
        return panel == MigalaPanels.english && route.allowEnglishSuggestions
    }

    private static func trailingEnglishWord(in before: String?) -> String {
        guard let before, !before.isEmpty else { return "" }
        let chars = Array(before.suffix(32))
        var idx = chars.count
        while idx > 0 {
            let ch = chars[idx - 1]
            if isAsciiEnglishLetter(ch) {
                idx -= 1
            } else if ch == "'" && idx >= 2 && isAsciiEnglishLetter(chars[idx - 2]) && idx < chars.count {
                idx -= 1
            } else {
                break
            }
        }
        return String(chars[idx..<chars.count])
    }

    private func handleEnglishWordChar(_ ch: Character, rawText: String, editor: MigalaEditorClient) {
        dropCodeBucketAnchor()
        if englishPrefix.isEmpty {
            let seed = Self.trailingEnglishWord(in: editor.documentContextBeforeInput())
            englishPrefix = seed.count <= 31 ? (seed + String(ch)) : String(ch)
        } else {
            englishPrefix.append(ch)
        }
        editor.insertText(rawText)
        state.predictions = []
        state.aiPromotedText = nil

        if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
            rollingContext = String((rollingContext + rawText).suffix(Self.maxRollingContext))
            let ctxSnapshot = rollingContext
            worker.async { [weak self] in
                self?.engine?.setContext(ctxSnapshot)
            }
        }

        if englishPrefix.count > 48 {
            clearEnglishComposition(publishNow: true)
        } else {
            refreshEnglishSuggestions()
        }
    }

    private func selectEnglishCandidate(index: Int, fallback: Candidate, editor: MigalaEditorClient) {
        let prefix = englishPrefix
        let chosen = (index >= 0 && index < state.composition.candidates.count)
            ? state.composition.candidates[index]
            : fallback
        englishPrefix = ""
        _ = nextCompositionRevision()
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil

        let revision = compositionRevision
        let mayLearn = permitsLearning(in: editor)
        let original = EditorAnchor(editor, readContext: !editor.route.privateInput)
        var confirmed = false
        if !prefix.isEmpty && chosen.text != prefix && !editor.route.privateInput {
            dropCodeBucketAnchor()
            if original.before?.hasSuffix(prefix) == true, original.selection?.isEmpty != false {
                for _ in 0..<prefix.count {
                    editor.deleteBackward()
                }
                let anchor = EditorAnchor(editor, readContext: permitsLearning(in: editor))
                guard self.editor === editor, revision == compositionRevision, anchor.document == original.document else { return }
                insertCandidateText(chosen.text, editor: editor)
                guard self.editor === editor, revision == compositionRevision, editor.documentIdentifier == original.document else { return }
                if mayLearn && permitsLearning(in: editor) {
                    confirmed = anchor.confirmsInsertion(chosen.text, observed: EditorAnchor(editor, readContext: true))
                }
                if confirmed && editor.route.allowChinese {
                    if rollingContext.hasSuffix(prefix) {
                        rollingContext.removeLast(prefix.count)
                    }
                    rollingContext = String((rollingContext + chosen.text).suffix(Self.maxRollingContext))
                    let ctxSnapshot = rollingContext
                    worker.async { [weak self] in
                        self?.engine?.setContext(ctxSnapshot)
                    }
                }
            }
        }

        if confirmed && permitsLearning(in: editor) && chosen.text.count >= 2 {
            let wordToLearn = chosen.text
            let rev = desiredSchemeRevision
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            worker.async { [weak self] in
                guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.learn(word: wordToLearn, pinyin: "@en")
            }
        }

        publish()
    }

    private func clearEnglishComposition(publishNow: Bool) {
        englishPrefix = ""
        _ = nextCompositionRevision()
        state.composition = Composition()
        if publishNow {
            publish()
        }
    }

    private func refreshEnglishSuggestions() {
        let prefixSnapshot = englishPrefix
        guard !prefixSnapshot.isEmpty else {
            clearEnglishComposition(publishNow: true)
            return
        }
        let compRev = nextCompositionRevision()
        let rev = desiredSchemeRevision
        let mode = state.settings.chineseMode
        let fuzzy = state.settings.fuzzyFlags

        worker.async { [weak self] in
            guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
            let cands = native.suggestEnglish(prefix: prefixSnapshot, limit: 16)
            self.postToMain {
                guard self.compositionRevision == compRev, self.englishPrefix == prefixSnapshot else { return }
                if cands.isEmpty {
                    self.state.composition = Composition()
                } else {
                    self.state.composition = Composition(
                        preedit: prefixSnapshot,
                        candidates: cands
                    )
                }
                self.state.predictions = []
                self.state.aiPromotedText = nil
                self.publish()
            }
        }
    }

    private func commitTextDirectly(
        _ value: String,
        editor: MigalaEditorClient,
        cursorInsidePair: Bool = false,
        triggerPrediction: Bool
    ) {
        dropCodeBucketAnchor()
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
            let request = triggerPrediction ? predictionRequest : nil

            worker.async { [weak self] in
                guard let self, let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.setContext(ctxSnapshot)
                guard let request else { return }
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
                            guard self.predictionRequest == request, self.state.aiModelActive else { return }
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
                    guard self.predictionRequest == request else { return }
                    self.state.predictions = finalPreds
                    self.state.aiPromotedText = promotedText
                    self.publish()
                }
            }
        }
        publish()
    }

    private func permitsLearning(in editor: MigalaEditorClient) -> Bool {
        let route = editor.route
        return route.allowLearning && !route.privateInput
    }

    private static func trustedBucketAnchor(_ anchor: EditorAnchor) -> EditorAnchor? {
        guard anchor.document != nil, anchor.selection?.isEmpty != false,
              let last = anchor.before?.unicodeScalars.last?.value,
              (0x3400...0x4DBF).contains(last) || (0x4E00...0x9FFF).contains(last)
                || (0x20000...0x2A6DF).contains(last) else { return nil }
        // The shared decoder additionally requires an indexed suffix before it can
        // apply even the code-only prior.
        return anchor
    }

    @discardableResult
    private func validateCodeBucketAnchor() -> Bool {
        guard let codeBucketAnchor else { return false }
        if let editor, editor.route.allowChinese, permitsLearning(in: editor),
           EditorAnchor(editor, readContext: true) == codeBucketAnchor { return false }
        dropCodeBucketAnchor()
        return true
    }

    private func dropCodeBucketAnchor() {
        guard codeBucketAnchor != nil else { return }
        codeBucketAnchor = nil
        codeBucketSnapshotNeedsRefresh = true
        // Turning off refreshes any active native composition without touching its legacy context.
        worker.async { [weak self] in self?.engine?.setCodeBucketEnabled(false) }
    }

    private func cancelPendingCommit() {
        pendingCommit = nil
        queuedActions.removeAll()
    }

    private func drainActions(after commit: PendingEditorCommit) {
        guard pendingCommit?.revision == commit.revision else { return }
        pendingCommit = nil
        while pendingCommit == nil && !queuedActions.isEmpty {
            accept(queuedActions.removeFirst())
        }
    }

    private func selectChineseCandidate(index: Int, candidate: Candidate, editor: MigalaEditorClient) {
        let intent: MigalaLearningIntent = state.composition.candidates.first.map {
            sameCandidate($0, candidate) ? .defaultAcceptance : .correction
        } ?? .correction
        runEngineMutation(commitEditor: editor) { [weak self] native in
            guard let self, let resolved = self.resolveNativeCandidateIndex(uiIndex: index, candidate: candidate) else { return false }
            return native.selectCandidateDeferred(resolved, intent: intent)
        }
    }

    private func runEngineMutation(commitEditor: MigalaEditorClient? = nil, _ block: @escaping (MigalaCoreBridge) -> Bool) {
        let rev = desiredSchemeRevision
        let mode = state.settings.chineseMode
        let fuzzy = state.settings.fuzzyFlags
        let compRev = nextCompositionRevision()
        let commit = commitEditor.map { editor in
            let allowed = permitsLearning(in: editor)
            return PendingEditorCommit(revision: compRev, anchor: EditorAnchor(editor, readContext: allowed), mayLearn: allowed)
        }
        if let commit { pendingCommit = commit }
        let mayUseContext = editor.map { permitsLearning(in: $0) } ?? false
        let ctx = mayUseContext ? rollingContext : ""
        let allowAi = state.aiModelActive && mayUseContext
        let request = mayUseContext ? predictionRequest : nil
        let bucketAnchor = codeBucketAnchor

        worker.async { [weak self] in
            guard let self else { return }
            guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy),
                  block(native), let snap = native.snapshot() else {
                if let commit {
                    self.postToMain { self.drainActions(after: commit) }
                }
                return
            }
            self.deliverSnapshotFromWorker(snap, compRev: compRev, context: ctx, allowAi: allowAi, bucketAnchor: bucketAnchor, predictionRequest: request, commit: commit)
        }
    }

    private func resolveNativeCandidateIndex(uiIndex: Int, candidate: Candidate) -> Int? {
        if uiIndex >= 0 && uiIndex < rawEngineCandidates.count && sameCandidate(rawEngineCandidates[uiIndex], candidate) {
            return uiIndex
        }
        if let exact = rawEngineCandidates.firstIndex(where: { sameCandidate($0, candidate) }) {
            return exact
        }
        if let byText = rawEngineCandidates.firstIndex(where: { $0.text == candidate.text && $0.consumedSyllables == candidate.consumedSyllables }) {
            return byText
        }
        return nil
    }

    private func sameCandidate(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        lhs.text == rhs.text && lhs.pinyin == rhs.pinyin && lhs.consumedSyllables == rhs.consumedSyllables
    }

    private func deliverSnapshotFromWorker(
        _ snap: MigalaEngineSnapshot,
        compRev: Int64,
        context: String,
        allowAi: Bool,
        bucketAnchor: EditorAnchor?,
        predictionRequest: Int64? = nil,
        commit: PendingEditorCommit? = nil
    ) {
        rawEngineCandidates = snap.composition.candidates
        var effectiveComp = snap.composition
        var promotedText: String?
        var nextContext = context
        if let committed = snap.committedText, !committed.isEmpty, commit?.mayLearn == true {
            nextContext = String((nextContext + committed).suffix(Self.maxRollingContext))
        }

        // A partial selection can both commit a prefix and leave active input. In that case,
        // score only the remainder, using the context that will exist after the prefix is inserted.
        let expectedContext = nextContext
        if effectiveComp.active && allowAi && !expectedContext.isEmpty {
            if let syncRerank = reranker?.rerankWithSyncWindow(
                committedContext: expectedContext,
                composition: effectiveComp,
                syncBudgetMs: 10,
                onAsyncLate: { [weak self] _, late in
                    // Post behind this operation so the editor receives the prefix and base tail first.
                    self?.worker.async { [weak self] in
                        self?.postToMain { [weak self] in
                            guard let self, self.compositionRevision == compRev, self.state.composition.active,
                                  self.state.aiModelActive, self.rollingContext == expectedContext else { return }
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
        if let predictionRequest, !effectiveComp.active, let committed = snap.committedText, !committed.isEmpty, !nextContext.isEmpty {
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
                        self?.worker.async { [weak self] in
                            self?.postToMain {
                                guard let self, self.compositionRevision == compRev, !self.state.composition.active else { return }
                                guard self.predictionRequest == predictionRequest, self.state.aiModelActive,
                                      self.rollingContext == expectedContext, self.pendingCommit == nil,
                                      let editor = self.editor, self.permitsLearning(in: editor) else { return }
                                self.state.predictions = latePred.predictions
                                self.state.aiPromotedText = latePred.promoted ? latePred.predictions.first : nil
                                self.publish()
                            }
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
            guard let self else { return }
            guard self.compositionRevision == compRev else {
                if self.pendingCommit?.revision == compRev {
                    self.invalidateComposition(clearContext: true)
                }
                return
            }
            if bucketAnchor != nil { self.validateCodeBucketAnchor() }
            if bucketAnchor != nil && self.codeBucketAnchor != bucketAnchor {
                if commit != nil, committedToInsert?.isEmpty == false {
                    self.invalidateComposition(clearContext: true)
                } else {
                    self.runEngineMutation { _ in true }
                    if let commit { self.drainActions(after: commit) }
                }
                return
            }
            self.codeBucketSnapshotNeedsRefresh = false
            if let commit, let committedToInsert, !committedToInsert.isEmpty {
                guard let editor = self.editor,
                      self.applyCandidateCommit(committedToInsert, snapshot: snap, commit: commit, editor: editor) else { return }
            }
            let showRerank = effectiveComp.active && self.state.aiModelActive && self.rollingContext == expectedContext
            self.state.composition = showRerank ? effectiveComp : snap.composition
            let showPredictions = !effectiveComp.active && predictionRequest != nil && self.predictionRequest == predictionRequest
                && self.rollingContext == expectedContext
            self.state.predictions = showPredictions ? postCommitPredictions : []
            self.state.aiPromotedText = (showRerank || showPredictions) ? promotedText : nil
            self.publish()
            if let commit { self.drainActions(after: commit) }
        }
    }

    private func applyCandidateCommit(
        _ text: String, snapshot: MigalaEngineSnapshot, commit: PendingEditorCommit, editor: MigalaEditorClient
    ) -> Bool {
        guard pendingCommit?.revision == commit.revision else { return false }
        let allowedBefore = permitsLearning(in: editor)
        let before = EditorAnchor(editor, readContext: commit.mayLearn && allowedBefore)
        guard allowedBefore == commit.mayLearn, before == commit.anchor else {
            invalidateComposition(clearContext: true)
            return false
        }

        insertCandidateText(text, editor: editor)
        // insertText can synchronously reenter the coordinator or switch the proxy's document.
        guard self.editor === editor, compositionRevision == commit.revision else {
            if pendingCommit?.revision == commit.revision { invalidateComposition(clearContext: true) }
            return false
        }
        let allowedAfter = commit.mayLearn && allowedBefore && permitsLearning(in: editor)
        let after = EditorAnchor(editor, readContext: allowedAfter)
        guard before.document == after.document else {
            invalidateComposition(clearContext: true)
            return false
        }

        let confirmed = allowedAfter && before.confirmsInsertion(text, observed: after)
        let learn = confirmed && !hasUnconfirmedPrefix && (confirmedPrefixAnchor.map { $0 == before } ?? true)
        if allowedAfter, !confirmed, before.before != nil, after.before != nil {
            // A readable but different or unchanged editor state isn't safe to continue from.
            invalidateComposition(clearContext: true)
            return false
        }
        hasUnconfirmedPrefix = snapshot.composition.active && !learn
        confirmedPrefixAnchor = snapshot.composition.active && learn ? after : nil
        if allowedAfter, editor.route.allowChinese {
            rollingContext = String((rollingContext + text).suffix(Self.maxRollingContext))
        } else {
            rollingContext = ""
        }
        let context = rollingContext
        if !snapshot.composition.active {
            // Only a confirmed candidate may supply a new predecessor. The
            // shared resolver examines at most four trailing Han scalars; keep
            // the Stage-1 write but require readback to corroborate that suffix.
            let suffix = String(context.unicodeScalars.suffix(4))
            codeBucketAnchor = learn && editor.route.allowChinese && after.before?.hasSuffix(suffix) == true
                ? Self.trustedBucketAnchor(after) : nil
            codeBucketSnapshotNeedsRefresh = false
        } else if !learn || !editor.route.allowChinese {
            dropCodeBucketAnchor()
        } else if codeBucketAnchor != nil {
            // The native pass skips remaining input after a partial commit.
            codeBucketAnchor = Self.trustedBucketAnchor(after)
        }
        let bucketEnabled = codeBucketAnchor != nil
        // Enqueue confirmed learning before the caller drains keys onto this same serial worker.
        worker.async { [weak self] in
            guard let native = self?.engine else { return }
            native.setCodeBucketEnabled(bucketEnabled)
            // The native session already holds any selected prefix until the tail completes.
            if !snapshot.composition.active || !allowedAfter {
                native.setContext(context.isEmpty ? nil : context)
            }
            if learn, let phrase = snapshot.completedPhrase, let reading = snapshot.deferredReading,
               let intent = snapshot.deferredLearningIntent {
                native.learnMandarin(word: phrase, pinyin: reading, intent: intent)
            }
        }
        return true
    }

    private func insertCandidateText(_ text: String, editor: MigalaEditorClient) {
        insertingCandidate = true
        defer { insertingCandidate = false }
        editor.insertText(text)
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
