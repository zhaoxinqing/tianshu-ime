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
    private let worker: DispatchQueue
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
    private var generation: Int64 = 0
    private var compositionRevision: Int64 = 0
    private var pendingActions: [() -> Void] = []
    private var activeMutation: Int64?
    private var drainingActions = false
    // A preference change invalidates pending predictions without disrupting composition or commits.
    private var predictionRevision: Int64 = 0

    private var predictionRequest: Int64? {
        guard let route = editor?.route, route.allowLearning && !route.privateInput else { return nil }
        return state.settings.nextWordPredictionEnabled ? predictionRevision : nil
    }

    public init(
        engineFactory: @escaping () -> MigalaCoreBridge?,
        schemeProvider: @escaping () -> LocalAssetStore.LoadedScheme? = { nil },
        reranker: NeuralRerankerSession? = nil,
        worker: DispatchQueue = DispatchQueue(label: "org.zacard.migalaime.session-engine", qos: .userInteractive),
        postToMain: @escaping (@escaping () -> Void) -> Void = { block in
            if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
        },
        onRender: @escaping (String, KeyboardUiState) -> Void,
        onVoiceTrigger: @escaping () -> Void = {}
    ) {
        self.engineFactory = engineFactory
        self.schemeProvider = schemeProvider
        self.reranker = reranker
        self.worker = worker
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
        pendingActions.removeAll()
        activeMutation = nil
        generation &+= 1
        compositionRevision &+= 1
        reranker?.cancelPending()

        let schemeChanged = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        self.editor = editor
        let route = editor.route
        panel = route.allowChinese && MigalaPanels.isChinese(route.panel) ? state.settings.chineseMode.panelId : route.panel
        previousPanels.removeAll()

        let leftContext = route.allowChinese && route.allowLearning && !route.privateInput ? editor.documentContextBeforeInput() : nil
        if let leftContext {
            rollingContext = String(leftContext.suffix(Self.maxRollingContext))
        } else {
            rollingContext = ""
        }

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
        publish()

        if route.allowChinese || route.allowEnglishSuggestions {
            let token = generation
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            let rev = desiredSchemeRevision
            worker.async { [weak self] in
                guard let self else { return }
                guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.clear()
                self.rawEngineCandidates = []
                native.setContext(leftContext)
                _ = token
            }
        }
    }

    public func finish() {
        pendingActions.removeAll()
        activeMutation = nil
        generation &+= 1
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
            self?.engine?.setContext(nil)
        }
    }

    public func applySettings(_ newSettings: KeyboardSettings) {
        enqueueAction { [weak self] in self?.applySettingsInOrder(newSettings) }
    }

    private func applySettingsInOrder(_ newSettings: KeyboardSettings) {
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
                        self.deliverSnapshotFromWorker(MigalaEngineSnapshot(composition: snap.composition), compRev: compRev, context: ctx, allowAi: allowAi)
                    }
                }
            }
            publish()
        }
    }

    public func reloadScheme() {
        enqueueAction { [weak self] in self?.reloadSchemeInOrder() }
    }

    private func reloadSchemeInOrder() {
        desiredSchemeRevision &+= 1
        state.schemeHints = schemeProvider()?.hints
        invalidateComposition(clearContext: false)
    }

    public func refreshUserDictionary() {
        enqueueAction { [weak self] in self?.refreshUserDictionaryInOrder() }
    }

    private func refreshUserDictionaryInOrder() {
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
        worker.async { [weak self] in
            guard let self, let native = self.engine else { return }
            native.refreshUserDictionary()
            if let snap = native.snapshot(), snap.composition.active {
                self.deliverSnapshotFromWorker(MigalaEngineSnapshot(composition: snap.composition), compRev: compRev, context: ctx, allowAi: allowAi)
            }
        }
    }

    public func textDidChangeExternally() {
        enqueueAction { [weak self] in self?.textDidChangeInOrder() }
    }

    private func textDidChangeInOrder() {
        guard let editor else { return }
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
            }
            return
        }
        if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
            let before = editor.documentContextBeforeInput() ?? ""
            let context = String(before.suffix(Self.maxRollingContext))
            if context != rollingContext {
                syncEditedContext(context)
                publish()
            }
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
        enqueueAction { [weak self] in self?.commitDictationInOrder(rawText) }
    }

    private func commitDictationInOrder(_ rawText: String) {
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
        enqueueAction { [weak self] in self?.acceptInOrder(action) }
    }

    private func enqueueAction(_ action: @escaping () -> Void) {
        pendingActions.append(action)
        drainActions()
    }

    private func drainActions() {
        guard !drainingActions else { return }
        drainingActions = true
        defer { drainingActions = false }
        while activeMutation == nil && !pendingActions.isEmpty {
            pendingActions.removeFirst()()
        }
    }

    private func completeMutation(_ revision: Int64) {
        guard activeMutation == revision else { return }
        activeMutation = nil
        drainActions()
    }

    private func acceptInOrder(_ action: KeyboardAction) {
        guard let editor else { return }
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

        case .toggleShuangpinHints:
            var updated = state.settings
            updated.shuangpinHints.toggle()
            applySettingsInOrder(updated)

        case .togglePinyin:
            let nextMode = state.settings.chineseMode.next()
            var updated = state.settings
            updated.chineseMode = nextMode
            applySettingsInOrder(updated)

        case .setMode(let mode):
            var updated = state.settings
            updated.chineseMode = mode
            applySettingsInOrder(updated)

        case .setOneHanded(let mode):
            var updated = state.settings
            updated.oneHanded = mode
            applySettingsInOrder(updated)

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
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: true)
            } else if state.composition.active {
                invalidateComposition(clearContext: true)
            }
            editor.adjustTextPosition(byCharacterOffset: delta)
            syncEditedContext("")
            publish()

        case .digit(let value):
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if panel == MigalaPanels.chinese && editor.route.allowChinese {
                guard let ch = String(value).first else { return }
                runEngineMutation { native in
                    native.inputKeyDeferred(ch)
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

        case .select(let index, let candidate):
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                selectEnglishCandidate(index: index, fallback: candidate, editor: editor)
                return
            }
            guard state.composition.active else { return }
            runEngineMutation { [weak self] native in
                guard let resolvedIndex = self?.resolveNativeCandidateIndex(uiIndex: index, candidate: candidate) else { return false }
                return native.selectCandidateDeferred(resolvedIndex)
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
            guard editor.route.allowLearning && !editor.route.privateInput else { return }
            runEngineMutation { native in
                native.pin(word: candidate.text, pinyin: candidate.pinyin, value: !candidate.pinned)
            }

        case .block(let candidate):
            guard editor.route.allowLearning && !editor.route.privateInput else { return }
            runEngineMutation { native in
                native.block(word: candidate.text, pinyin: candidate.pinyin, value: true)
            }

        case .backspace:
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                englishPrefix.removeLast()
                state.predictions = []
                state.aiPromotedText = nil
                editor.deleteBackward()
                syncEditedContext(String(rollingContext.dropLast()))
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
                state.predictions = []
                state.aiPromotedText = nil
                editor.deleteBackward()
                syncEditedContext(String(rollingContext.dropLast()))
                publish()
            }

        case .enter:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if MigalaPanels.isChinese(panel) && state.composition.active {
                if state.settings.chineseMode.isShuangpin26 || state.settings.chineseMode.isFourteen {
                    if let top = state.composition.candidates.first {
                        acceptInOrder(.select(index: 0, candidate: top))
                    } else {
                        acceptInOrder(.clear)
                    }
                    return
                }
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
                syncEditedContext("")
                editor.insertText("\n")
                publish()
            }

        case .text(let value, let cursorInsidePair):
            if MigalaPanels.isChinese(panel) && state.composition.active {
                if value == " " {
                    // Spacebar commits top visible candidate (respecting AI reranker order) when composing!
                    if let topCand = state.composition.candidates.first {
                        acceptInOrder(.select(index: 0, candidate: topCand))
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
        generation &+= 1
        _ = nextCompositionRevision()
        reranker?.cancelPending()
        englishPrefix = ""
        if clearContext {
            rollingContext = ""
        }
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil
        publish()

        worker.async { [weak self] in
            self?.rawEngineCandidates = []
            self?.engine?.clear()
            if clearContext {
                self?.engine?.setContext(nil)
            }
        }
    }

    // MARK: - Offline English Word Prediction & Completion

    private func syncEditedContext(_ context: String) {
        rollingContext = context
        _ = nextCompositionRevision()
        state.predictions = []
        state.aiPromotedText = nil
        worker.async { [weak self] in self?.engine?.setContext(context.isEmpty ? nil : context) }
    }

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
        guard state.composition.preedit == prefix, state.composition.candidates.indices.contains(index),
              state.composition.candidates[index] == fallback else { return }
        guard editor.selectedText()?.isEmpty != false, editor.documentContextBeforeInput()?.hasSuffix(prefix) == true else {
            clearEnglishComposition(publishNow: true)
            return
        }
        let chosen = fallback
        englishPrefix = ""
        _ = nextCompositionRevision()
        state.composition = Composition()
        state.predictions = []
        state.aiPromotedText = nil

        if !prefix.isEmpty && chosen.text != prefix {
            for _ in 0..<prefix.count { editor.deleteBackward() }
            editor.insertText(chosen.text)
            if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
                if rollingContext.hasSuffix(prefix) { rollingContext.removeLast(prefix.count) }
                syncEditedContext(String((rollingContext + chosen.text).suffix(Self.maxRollingContext)))
            }
        }

        if editor.route.allowLearning && !editor.route.privateInput && (index > 0 || chosen.text.count >= 2) {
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
        if state.composition.preedit != prefixSnapshot {
            state.composition = Composition(preedit: prefixSnapshot)
            publish()
        }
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

    private func runEngineMutation(_ block: @escaping (MigalaCoreBridge) -> Bool) {
        let rev = desiredSchemeRevision
        let mode = state.settings.chineseMode
        let fuzzy = state.settings.fuzzyFlags
        let compRev = nextCompositionRevision()
        let ctx = rollingContext
        let allowAi = state.aiModelActive
        let request = predictionRequest
        activeMutation = compRev

        worker.async { [weak self] in
            guard let self else { return }
            guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else {
                self.postToMain { self.completeMutation(compRev) }
                return
            }
            let applied = block(native)
            guard let snap = native.snapshot() else {
                self.postToMain { self.completeMutation(compRev) }
                return
            }
            // A failed operation can still supersede a pending render. Publish the current composition without replaying its last commit.
            let result: MigalaEngineSnapshot
            if !applied {
                result = MigalaEngineSnapshot(composition: snap.composition)
            } else if snap.action == "DirectPunctuation" {
                result = MigalaEngineSnapshot(composition: snap.composition, committedText: "，")
            } else {
                result = snap
            }
            self.deliverSnapshotFromWorker(result, compRev: compRev, context: ctx, allowAi: allowAi,
                predictionRequest: request, completesMutation: true)
        }
    }

    private func resolveNativeCandidateIndex(uiIndex: Int, candidate: Candidate) -> Int? {
        if uiIndex >= 0 && uiIndex < rawEngineCandidates.count && sameCandidate(rawEngineCandidates[uiIndex], candidate) {
            return uiIndex
        }
        return rawEngineCandidates.firstIndex { sameCandidate($0, candidate) }
    }

    private func sameCandidate(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        lhs.text == rhs.text && lhs.pinyin == rhs.pinyin && lhs.consumedSyllables == rhs.consumedSyllables
    }

    private func deliverSnapshotFromWorker(
        _ snap: MigalaEngineSnapshot,
        compRev: Int64,
        context: String,
        allowAi: Bool,
        predictionRequest: Int64? = nil,
        completesMutation: Bool = false
    ) {
        rawEngineCandidates = snap.composition.candidates
        var effectiveComp = snap.composition
        var promotedText: String?
        var nextContext = context
        if let committed = snap.committedText, !committed.isEmpty {
            nextContext = String((nextContext + committed).suffix(Self.maxRollingContext))
            engine?.setContext(nextContext)
        }

        if effectiveComp.active && allowAi {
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
                        self?.postToMain {
                            guard let self, self.compositionRevision == compRev, !self.state.composition.active else { return }
                            guard self.predictionRequest == predictionRequest, self.state.aiModelActive else { return }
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
            guard let self else { return }
            defer { if completesMutation { self.completeMutation(compRev) } }
            guard self.compositionRevision == compRev else { return }
            if let committedToInsert, !committedToInsert.isEmpty, let editor = self.editor {
                editor.insertText(committedToInsert)
                if editor.route.allowChinese && editor.route.allowLearning && !editor.route.privateInput {
                    self.rollingContext = String((self.rollingContext + committedToInsert).suffix(Self.maxRollingContext))
                    if let phrase = snap.completedPhrase, let reading = snap.deferredReading {
                        self.worker.async { [weak self] in
                            self?.engine?.learn(word: phrase, pinyin: reading)
                        }
                    }
                }
            }
            guard self.compositionRevision == compRev else { return }
            self.state.composition = effectiveComp
            let showPredictions = !effectiveComp.active && predictionRequest != nil && self.predictionRequest == predictionRequest
            self.state.predictions = showPredictions ? postCommitPredictions : []
            self.state.aiPromotedText = (effectiveComp.active || showPredictions) ? promotedText : nil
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
