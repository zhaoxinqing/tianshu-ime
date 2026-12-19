import Foundation

/// Platform-neutral abstraction over iOS `UITextDocumentProxy` (and unit test mock editors).
public protocol MigalaEditorClient: AnyObject {
    var isCurrentDocument: Bool { get }
    var route: EditorRoute { get }
    var hasClipboardAccess: Bool { get }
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
    private var extendingCode = false
    private var selecting = false
    private var awaitingReadablePosition = false
    private var hasSelectedSegment = false
    private var segmentsConfirmed = true
    private var learningAllowedAtStart = false
    private var drainingActions = false

    private var canLearn: Bool {
        guard let route = editor?.route else { return false }
        return learningAllowedAtStart && route.allowLearning && !route.privateInput
    }

    // A preference change invalidates pending predictions without disrupting composition or commits.
    private var predictionRevision: Int64 = 0

    private var predictionRequest: Int64? {
        guard canLearn else { return nil }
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

    private var lastComposition = Composition()
    private var publishedPredictionRevision: Int64 = 0
    private var lastPredictions: [String] = []

    // UITextDocumentProxy exposes surrounding text, not an absolute document offset.
    private struct Position: Equatable {
        var before: String?
        var after: String?
        var selection: String?
        // Only retain characters displaced by our own inserts. A delayed delete
        // can bring them back into the 48-character proxy window.
        private var displaced = ""

        static func == (lhs: Position, rhs: Position) -> Bool {
            (lhs.before ?? "") == (rhs.before ?? "") && (lhs.after ?? "") == (rhs.after ?? "") &&
                lhs.selection == rhs.selection
        }

        static var empty: Position { Position() }
        private init() {}

        func inserting(_ value: String) -> Position {
            let before = before ?? ""
            var next = self
            let combined = before + value
            next.before = String(combined.suffix(48))
            next.displaced = String((displaced + combined.dropLast(48)).suffix(32))
            next.selection = nil
            return next
        }

        // Predict from the live proxy window before truncating it. Repeated text
        // can move while both 48-character samples remain byte-for-byte equal.
        func moving(_ delta: Int, collapseLeft: Bool?, in editor: MigalaEditorClient) -> Position? {
            guard editor.isCurrentDocument, !editor.route.privateInput else { return nil }
            var left = editor.documentContextBeforeInput() ?? ""
            var right = editor.documentContextAfterInput() ?? ""
            let selected = editor.selectedText() ?? ""
            guard (before ?? "") == String(left.suffix(48)), (after ?? "") == String(right.prefix(48)),
                  (selection ?? "") == String(selected.prefix(48)) else { return nil }
            var next = self
            next.selection = nil
            next.displaced = ""
            // A selection collapses to the first requested edge. Later moves
            // start at that edge, even if their signed sum crosses zero.
            if let collapseLeft {
                if collapseLeft { right = selected + right }
                else { left += selected }
            }
            let amount = abs(delta)
            if delta < 0 {
                next.before = String(left.dropLast(amount).suffix(48))
                next.after = String((left.suffix(amount) + right.prefix(48)).prefix(48))
            } else {
                next.before = String((left.suffix(48) + right.prefix(amount)).suffix(48))
                next.after = String(right.dropFirst(amount).prefix(48))
            }
            return next == self ? nil : next
        }

        // Some proxies expose nil at an edge, others keep one side unavailable.
        // In either case require the entire readable side and the exact selection.
        func matchesCursor(_ actual: Position, from origin: Position?) -> Bool {
            guard selection == actual.selection, let origin else { return false }
            if actual.after == nil && (origin.after == nil || after == "") {
                return actual.before != nil && actual.before == before
            }
            if actual.before == nil && (origin.before == nil || before == "") {
                return actual.after != nil && actual.after == after
            }
            return false
        }

        // A fixed-width proxy can refill the departing edge with another
        // identical character. The predicted shorter position is still useful
        // for a delayed callback, but must not block another gesture or write.
        func mayRefill(to next: Position) -> Bool {
            guard selection == nil, next.selection == nil, let before, let after,
                  let left = next.before, let right = next.after,
                  !before.isEmpty, !after.isEmpty else { return false }
            if left.count < before.count {
                return before.hasSuffix(left) && right.hasPrefix(after)
            }
            return right.count < after.count && after.hasPrefix(right) && left.hasSuffix(before)
        }

        func deletingBackward() -> Position? {
            var next = self
            if selection != nil {
                next.selection = nil
            } else if let before, !before.isEmpty {
                let refill = next.displaced.popLast().map { String($0) } ?? ""
                next.before = refill + before.dropLast()
            } else {
                return nil
            }
            return next
        }

        init?(_ editor: MigalaEditorClient) {
            guard editor.isCurrentDocument, !editor.route.privateInput else { return nil }
            before = editor.documentContextBeforeInput().map { String($0.suffix(48)) }
            after = editor.documentContextAfterInput().map { String($0.prefix(48)) }
            selection = editor.selectedText().flatMap { $0.isEmpty ? nil : String($0.prefix(48)) }
            if before == nil && after == nil && selection == nil { return nil }
        }
    }

    private var position: Position?
    // All text inserts share the same document order, including punctuation,
    // newline and English. Only mixed writes request a refusal check.
    private struct PendingEditorChange {
        let expected: Position
        let mixed: Bool
        var cursorDelta: Int? = nil
        var collapseLeft: Bool? = nil
    }
    private var pendingEdits: [PendingEditorChange] = []
    private var possibleCursorEcho: PendingEditorChange?
    private var readbackCheck: DispatchWorkItem?
    private var refusalNotice: Int64?
    private var writing = false

    private func clearReadbackCheck() {
        readbackCheck?.cancel()
        readbackCheck = nil
        if refusalNotice == state.noticeId && !state.notice.isEmpty {
            state.notice = ""
            state.noticeId &+= 1
            publish()
        }
        refusalNotice = nil
    }

    private func resetEdits() {
        possibleCursorEcho = nil
        pendingEdits.removeAll()
        clearReadbackCheck()
    }

    private func acknowledge(_ current: Position?) -> Bool {
        if current == position { return true }
        if let echo = possibleCursorEcho, current == echo.expected {
            possibleCursorEcho = nil
            position = current
            return true
        }
        guard let current, let index = pendingEdits.firstIndex(where: {
            $0.expected == current || ($0.cursorDelta != nil && $0.expected.matchesCursor(current, from: position))
        }) else { return false }
        position = pendingEdits[index].cursorDelta == nil ? pendingEdits[index].expected : current
        pendingEdits.removeFirst(index + 1)
        if !pendingEdits.contains(where: { $0.mixed }) { clearReadbackCheck() }
        return true
    }

    // A readable but unchanged prefix can mean either refusal or proxy lag.
    // Recheck once on the main thread. No retry or deferred learning occurs.
    private func scheduleReadbackCheck(_ editor: MigalaEditorClient) {
        readbackCheck?.cancel()
        let session = state.sessionId
        let notice = state.noticeId
        let check = DispatchWorkItem { [weak self, weak editor] in
            guard let self, let editor, self.editor === editor, editor.isCurrentDocument,
                  self.state.sessionId == session, !editor.route.privateInput else { return }
            self.readbackCheck = nil
            guard self.validatePosition(), self.position?.before != nil,
                  self.pendingEdits.contains(where: { $0.mixed }), self.state.noticeId == notice else { return }
            self.showNotice("未确认输入，请检查原文")
            self.refusalNotice = self.state.noticeId
        }
        readbackCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700), execute: check)
    }

    // Host operations such as moving the cursor or invoking an edit command
    // invalidate the insertion sequence. Plain inserts and deletes keep it.
    private func performHostOperation(_ editor: MigalaEditorClient, _ operation: () -> Void) {
        resetEdits()
        writing = true
        defer {
            writing = false
            if self.editor === editor { position = Position(editor) }
        }
        operation()
    }

    private func applyEdit(_ editor: MigalaEditorClient, expected: Position?, mixed: Bool,
                           followUpOnly: Position? = nil, cursorDelta: Int? = nil,
                           collapseLeft: Bool? = nil, _ operation: () -> Void) {
        let session = state.sessionId
        possibleCursorEcho = nil
        if let expected {
            if pendingEdits.count == 32 {
                let dropped = pendingEdits.removeFirst()
                if let shift = dropped.cursorDelta, let next = pendingEdits[0].cursorDelta {
                    pendingEdits[0].cursorDelta = shift + next
                    pendingEdits[0].collapseLeft = dropped.collapseLeft
                }
            }
            pendingEdits.append(PendingEditorChange(expected: expected, mixed: mixed, cursorDelta: cursorDelta,
                                                    collapseLeft: collapseLeft))
        }
        writing = true
        operation()
        writing = false
        guard self.editor === editor, editor.isCurrentDocument, state.sessionId == session else { return }
        let current = Position(editor)
        if !acknowledge(current) {
            // The host may accept just the following character. Keep the original
            // timer and allow a later full readback to resolve the uncertainty.
            if let current, current == followUpOnly, let expected,
               pendingEdits.count == 2, pendingEdits[0].mixed, readbackCheck != nil {
                pendingEdits = [PendingEditorChange(expected: expected, mixed: true)]
                position = current
                return
            }
            resetEdits()
            position = current
        }
    }

    private func deleteBackward(_ editor: MigalaEditorClient) {
        let expected = (pendingEdits.last?.expected ?? position)?.deletingBackward()
        applyEdit(editor, expected: expected, mixed: false) { editor.deleteBackward() }
    }

    // A late acknowledgement only protects the next preedit. Learning requires
    // exact synchronous readback of this write in the same document.
    @discardableResult private func insert(_ value: String, into editor: MigalaEditorClient, mixed: Bool = false) -> Bool {
        let origin = pendingEdits.last?.expected ?? position ?? .empty
        let expected = editor.route.privateInput ? nil : origin.inserting(value)
        let before = editor.route.privateInput ? "" : (editor.documentContextBeforeInput() ?? "")
        let suffix = editor.route.privateInput ? nil : editor.documentContextAfterInput()
        let session = state.sessionId
        let hadPendingEditorChanges = !pendingEdits.isEmpty
        let followUpOnly = !mixed && position?.selection == nil && pendingEdits.count == 1
            ? position?.inserting(value) : nil
        applyEdit(editor, expected: expected, mixed: mixed, followUpOnly: followUpOnly) { editor.insertText(value) }
        guard self.editor === editor, editor.isCurrentDocument, state.sessionId == session,
              !editor.route.privateInput, let after = editor.documentContextBeforeInput() else { return false }
        // Allow a fixed-size proxy window only when a changed readback contains
        // the entire insertion and a matching overlap from the original text.
        let combined = before + value
        let slid = after != before && after.count >= before.count && after.count < combined.count &&
            after.count >= value.count + 8 && after == combined.suffix(after.count)
        if (after == combined || slid) && editor.selectedText()?.isEmpty != false {
            return !hadPendingEditorChanges && (editor.documentContextAfterInput() ?? "") == (suffix ?? "")
        }
        guard mixed else { return false }
        if pendingEdits.contains(where: { $0.mixed }) {
            scheduleReadbackCheck(editor)
        } else if after.hasPrefix(before), after.count > before.count, value.hasPrefix(after.dropFirst(before.count)) {
            showNotice("输入框截断了内容，请检查")
        } else if !after.hasSuffix(value) {
            showNotice("未确认输入，请检查原文")
        }
        return false
    }

    // Keep the native preedit and the displayed ordering together. A selection in
    // flight is rolled back on the engine queue before the next input runs.
    private func recoverComposition(at current: Position?) {
        resetEdits()
        position = current
        if hasSelectedSegment { segmentsConfirmed = false }
        awaitingReadablePosition = current == nil
        state.sessionId &+= 1
        state.inputVersion &+= 1
        state.predictions = []
        rollingContext = ""
        if !extendingCode {
            _ = nextCompositionRevision()
            activeMutation = nil
        }
        if selecting {
            worker.async { [weak self] in
                guard let self, let native = self.engine else { return }
                native.settle(keep: false)
                self.rawEngineCandidates = native.snapshot()?.composition.candidates ?? []
                native.setContext(nil)
            }
        } else {
            worker.async { [weak self] in self?.engine?.setContext(nil) }
        }
        selecting = false
        showNotice(current == nil ? "暂时无法确认光标位置，请稍后重选" : "光标位置已变化，请重新选词")
        drainActions()
    }

    private func retirePosition(_ current: Position?) {
        resetEdits()
        position = current
        state.sessionId &+= 1
        state.notice = ""
        pendingActions.removeAll()
        activeMutation = nil
        extendingCode = false
        invalidateComposition(clearContext: true)
    }

    @discardableResult public func validatePosition() -> Bool {
        guard let editor, editor.isCurrentDocument else { return false }
        if writing || editor.route.privateInput { return true }
        let current = Position(editor)
        if acknowledge(current) { return !awaitingReadablePosition }
        if extendingCode || (MigalaPanels.isChinese(panel) && state.composition.active) {
            recoverComposition(at: current)
        } else {
            retirePosition(current)
        }
        return false
    }

    public func warmEngine() {
        let revision = desiredSchemeRevision
        worker.async { [weak self] in
            guard let self, self.engine == nil else { return }
            self.engine = self.engineFactory()
            self.engineSchemeRevision = revision
        }
    }

    // This is a live gesture, never a queued edit. Capture the session at DOWN
    // and revalidate the readable position before every change of direction.
    public func beginCursorDrag() -> ((Int) -> Bool)? {
        guard let editor, editor.isCurrentDocument, !editor.route.privateInput,
              !state.privateInput, !state.decoding, !state.composition.active,
              !writing, activeMutation == nil, pendingActions.isEmpty,
              let origin = Position(editor) else { return nil }
        // The first proxy snapshot may be unavailable in viewWillAppear.
        // Only rebase at DOWN while idle. Never retarget an active gesture.
        if !acknowledge(origin) {
            guard pendingEdits.isEmpty else { return nil }
            retirePosition(origin)
        }
        guard pendingEdits.allSatisfy({ $0.cursorDelta != nil }) else { return nil }
        let session = state.sessionId
        var moved = false
        return { [weak self, weak editor] delta in
            guard let self, let editor, self.editor === editor,
                  self.state.sessionId == session, editor.isCurrentDocument,
                  !editor.route.privateInput, !self.state.decoding, !self.state.composition.active,
                  self.state.voiceStatus.isEmpty, self.validatePosition(),
                  self.pendingEdits.allSatisfy({ $0.cursorDelta != nil }),
                  let current = self.position else { return false }
            let steps = min(128, max(-128, delta))
            // Clamp each projected step separately so a reversal from an edge
            // does not have to repay overshoot. The proxy performs the actual clamp.
            let projected = self.pendingEdits.last?.expected ?? current
            let available = steps < 0 ? projected.before : projected.after
            if projected.selection == nil && available?.isEmpty == true && self.pendingEdits.isEmpty { return true }
            let collapseLeft: Bool? = projected.selection == nil ? nil : steps < 0
            let distance = collapseLeft == nil ? min(abs(steps), available?.count ?? 0) : 0
            let shift = steps < 0 ? -distance : distance
            let prior = self.possibleCursorEcho?.cursorDelta ?? 0
            let offset = self.pendingEdits.reduce(prior + shift) { $0 + ($1.cursorDelta ?? 0) }
            let edge = self.pendingEdits.first?.collapseLeft ?? collapseLeft
            let expected = offset == 0 && edge == nil ? current : current.moving(offset, collapseLeft: edge, in: editor)
            guard self.state.sessionId == session, editor.isCurrentDocument, !editor.route.privateInput else { return false }
            self.applyEdit(editor, expected: expected, mixed: false, cursorDelta: prior + shift, collapseLeft: collapseLeft) {
                editor.adjustTextPosition(byCharacterOffset: steps)
            }
            guard self.state.sessionId == session, editor.isCurrentDocument else { return false }
            if prior != 0 && expected == current && self.position == current {
                // An ambiguous fixed-window echo has no pending intermediate
                // adjustment. Its inverse must not create a pending write.
                self.pendingEdits.removeAll { $0.cursorDelta != nil }
            } else if let expected, self.position == current, self.pendingEdits.count == 1,
                      self.pendingEdits.first?.expected == expected, current.mayRefill(to: expected) {
                self.possibleCursorEcho = self.pendingEdits.removeLast()
            }
            if !moved {
                moved = true
                self.syncEditedContext("")
                self.publish()
            }
            return true
        }
    }

    public func start(
        editor: MigalaEditorClient,
        settings: KeyboardSettings? = nil,
        schemeRevision: Int64 = 0,
        needsInputModeSwitchKey: Bool = false,
        clipboardSnippet: String? = nil
    ) {
        pendingActions.removeAll()
        state.sessionId &+= 1
        state.notice = ""
        activeMutation = nil
        extendingCode = false
        selecting = false
        awaitingReadablePosition = false
        hasSelectedSegment = false
        segmentsConfirmed = true
        generation &+= 1
        compositionRevision &+= 1
        reranker?.cancelPending()

        if let settings {
            if settings.nextWordPredictionEnabled != state.settings.nextWordPredictionEnabled {
                predictionRevision &+= 1
            }
            state.settings = settings
        }
        let schemeChanged = desiredSchemeRevision != schemeRevision
        desiredSchemeRevision = schemeRevision
        self.editor = editor
        resetEdits()
        position = Position(editor)
        let route = editor.route
        learningAllowedAtStart = route.allowLearning && !route.privateInput
        if route.privateInput {
            panel = route.panel == MigalaPanels.number ? MigalaPanels.number : MigalaPanels.english
        } else {
            panel = route.allowChinese && MigalaPanels.isChinese(route.panel) ? state.settings.chineseMode.panelId : route.panel
        }
        state.englishSymbols = !MigalaPanels.isChinese(panel)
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
        state.allowChinese = route.allowChinese && !route.privateInput
        state.privateInput = route.privateInput
        state.needsInputModeSwitchKey = needsInputModeSwitchKey
        state.schemeHints = hints
        state.aiModelActive = aiActive
        state.aiPromotedText = nil
        state.clipboardSuggestion = safeClip
        if !route.privateInput && (route.allowChinese || route.allowEnglishSuggestions) {
            let mode = state.settings.chineseMode
            let fuzzy = state.settings.fuzzyFlags
            let rev = desiredSchemeRevision
            worker.async { [weak self] in
                guard let self else { return }
                guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else { return }
                native.clear()
                self.rawEngineCandidates = []
                native.setContext(leftContext)
            }
        }
        publish()
    }

    public func finish() {
        state.sessionId &+= 1
        state.notice = ""
        pendingActions.removeAll()
        activeMutation = nil
        extendingCode = false
        generation &+= 1
        compositionRevision &+= 1
        reranker?.cancelPending()
        rollingContext = ""
        englishPrefix = ""
        editor = nil
        resetEdits()
        position = nil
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
        // Invalidate replies immediately, even if a commit is waiting for its
        // editor acknowledgement and the native refresh must remain queued.
        predictionRevision &+= 1
        reranker?.cancelPending()
        if !state.predictions.isEmpty {
            state.predictions = []
            state.aiPromotedText = nil
            publish()
        }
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
        guard !writing, let editor, editor.isCurrentDocument else { return }
        if editor.route.privateInput != state.privateInput {
            start(editor: editor, schemeRevision: desiredSchemeRevision, needsInputModeSwitchKey: state.needsInputModeSwitchKey)
            return
        }
        guard !editor.route.privateInput else { return }
        let current = Position(editor)
        // A stale immediate read after a round trip is indistinguishable from
        // its final position. Keep intermediate steps until the host notifies.
        if current == position, pendingEdits.last?.expected == current,
           pendingEdits.allSatisfy({ $0.cursorDelta != nil }) {
            pendingEdits.removeAll()
        }
        guard !acknowledge(current) else { return }
        let freshPreedit = activeMutation == nil && MigalaPanels.isChinese(panel) && state.composition.active &&
            pendingEdits.isEmpty && current?.selection == nil && position?.selection == nil && !hasSelectedSegment
        if selecting || extendingCode || freshPreedit {
            recoverComposition(at: current)
            return
        }
        retirePosition(current)
        if editor.route.allowChinese && canLearn {
            syncEditedContext(current?.before ?? "")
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
        let session = state.sessionId
        enqueueAction { [weak self] in
            guard let self, self.state.sessionId == session, self.validatePosition() else { return }
            self.commitDictationInOrder(rawText)
        }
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
        let submitted: KeyboardAction
        if case .select(let index, let candidate, nil) = action {
            submitted = .select(index: index, candidate: candidate, version: state.inputVersion)
        } else {
            submitted = action
        }
        switch action {
        case .switchPanel, .returnPanel, .setMode, .setOneHanded, .dismissClipboard, .clear:
            enqueueAction { [weak self] in self?.acceptInOrder(submitted) }
            return
        default: break
        }
        if activeMutation == nil && !state.composition.active, let editor, editor.isCurrentDocument {
            let current = Position(editor)
            if !acknowledge(current) {
                resetEdits()
                position = current
                syncEditedContext(canLearn ? current?.before ?? "" : "")
            }
        }
        let session = state.sessionId
        let submittedGeneration = generation
        let code = isCodeKey(submitted)
        enqueueAction { [weak self] in
            guard let self, self.editor?.isCurrentDocument == true else { return }
            let extendsPreedit = code && submittedGeneration == self.generation && self.isCodeKey(submitted)
            guard self.state.sessionId == session || extendsPreedit else { return }
            if self.editor?.route.privateInput == true && !self.state.privateInput {
                self.retirePosition(nil)
                return
            }
            guard self.validatePosition() || extendsPreedit else { return }
            self.acceptInOrder(submitted)
        }
    }

    // Only code keys that cannot commit text may survive a same-document move.
    private func isCodeKey(_ action: KeyboardAction) -> Bool {
        guard editor?.route.allowChinese == true, editor?.route.privateInput == false else { return false }
        switch action {
        case .pinyin(let key): return panel == MigalaPanels.fullPinyin && key != " "
        case .digit(let digit): return panel == MigalaPanels.chinese && (2...9).contains(digit)
        default: return false
        }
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
        extendingCode = false
        selecting = false
        drainActions()
        if activeMutation == nil && state.decoding { publish() }
    }

    private func acceptInOrder(_ action: KeyboardAction) {
        guard let editor, editor.isCurrentDocument else { return }
        if editor.route.privateInput {
            switch action {
            case .pinyin, .select, .selectPrediction, .mixed, .pasteClipboard: return
            case .text(let text, _) where text.unicodeScalars.contains(where: { $0.properties.isIdeographic }): return
            default: break
            }
        }
        switch action {
        case .utility(let kind, let version, let mode):
            guard MigalaPanels.isChinese(panel), editor.route.allowChinese, !editor.route.privateInput else { return }
            let expected: UtilityKind = kind == .period ? .comma : kind
            guard mode == state.settings.chineseMode, version == state.inputVersion,
                  expected == state.composition.utility(in: mode) else {
                showNotice("拼音已更新，请重按")
                return
            }
            switch kind {
            case .comma: acceptInOrder(.text("，"))
            case .period: acceptInOrder(.text("。"))
            case .clear: acceptInOrder(.clear)
            case .split: acceptInOrder(.pinyin("'"))
            }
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
            guard !editor.route.privateInput else {
                showNotice("私密输入框无法使用编辑功能")
                return
            }
            if kind == .selectAll {
                showNotice("请长按输入框，选择“全选”")
                return
            }
            if [.paste, .copy, .cut].contains(kind) && !editor.hasClipboardAccess {
                showNotice("剪贴板需要键盘完全访问权限")
                return
            }
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            } else if MigalaPanels.isChinese(panel) && state.composition.active {
                invalidateComposition(clearContext: true)
            }
            rollingContext = ""
            if kind == .up || kind == .down {
                guard let offset = lineOffset(kind, in: editor) else {
                    showNotice("无法定位相邻行，请在输入框中移动光标")
                    return
                }
                performHostOperation(editor) { editor.adjustTextPosition(byCharacterOffset: offset) }
            } else {
                performHostOperation(editor) { editor.performEdit(kind) }
            }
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

        case .mixed(let value):
            guard validatePosition(), MigalaPanels.isChinese(panel), editor.route.allowChinese, !editor.route.privateInput else { return }
            let comp = state.composition
            state.clipboardSuggestion = nil
            guard comp.active else {
                syncEditedContext("")
                insert(value, into: editor, mixed: true)
                publish()
                return
            }
            guard let top = comp.candidates.first, comp.canMix(in: state.settings.chineseMode) else {
                showNotice("\(value) 未输入，补全后重选")
                return
            }
            // A partial candidate must leave the original preedit intact, even after reranking.
            select(top, at: 0, mixed: value)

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

        case .dismissPredictions(let id):
            guard !state.composition.active, !state.predictions.isEmpty, id == state.predictionId else { return }
            predictionRevision &+= 1
            state.predictions = []
            state.aiPromotedText = nil
            publish()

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
            performHostOperation(editor) { editor.adjustTextPosition(byCharacterOffset: delta) }
            syncEditedContext("")
            publish()

        case .digit(let value):
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if panel == MigalaPanels.chinese && editor.route.allowChinese {
                guard let ch = String(value).first else { return }
                if value == 0 && state.composition.active &&
                    (state.settings.chineseMode == .t9Quanpin || state.composition.digits.count.isMultiple(of: 2)) {
                    commitComposition(editor: editor)
                } else {
                    // Custom schemes may use zero as a final in an unfinished pair.
                    runEngineMutation(selection: value == 0 && state.composition.active, code: isCodeKey(action)) { native in
                        native.inputKeyDeferred(ch)
                    }
                }
            } else {
                commitTextDirectly(String(value), editor: editor, triggerPrediction: false)
            }

        case .pinyin(let letter):
            if panel == MigalaPanels.fullPinyin && editor.route.allowChinese {
                runEngineMutation(selection: letter == " " && state.composition.active, code: isCodeKey(action)) { native in
                    native.inputPinyin(letter)
                }
            } else {
                commitTextDirectly(String(letter), editor: editor, triggerPrediction: false)
            }

        case .select(let index, let candidate, let version):
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                selectEnglishCandidate(index: index, fallback: candidate, editor: editor)
                return
            }
            guard version == nil || version == state.inputVersion else {
                showNotice("拼音已更新，请重新选词")
                return
            }
            guard state.composition.active else { return }
            select(candidate, at: index)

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
            guard canLearn else { return }
            runEngineMutation { native in
                native.pin(word: candidate.text, pinyin: candidate.pinyin, value: !candidate.pinned)
            }

        case .block(let candidate):
            guard canLearn else { return }
            runEngineMutation { native in
                native.block(word: candidate.text, pinyin: candidate.pinyin, value: true)
            }

        case .backspace:
            if !englishPrefix.isEmpty && panel == MigalaPanels.english {
                englishPrefix.removeLast()
                state.predictions = []
                state.aiPromotedText = nil
                deleteBackward(editor)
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
                deleteBackward(editor)
                syncEditedContext(String(rollingContext.dropLast()))
                publish()
            }

        case .enter:
            if !englishPrefix.isEmpty {
                clearEnglishComposition(publishNow: false)
            }
            if MigalaPanels.isChinese(panel) && state.composition.active {
                commitComposition(editor: editor, enter: true)
            } else {
                state.predictions = []
                state.aiPromotedText = nil
                syncEditedContext("")
                insert("\n", into: editor)
                publish()
            }

        case .text(let value, let cursorInsidePair):
            if MigalaPanels.isChinese(panel) && state.composition.active {
                let suffix = value == " " ? nil : Punctuation(text: value, cursorInsidePair: cursorInsidePair)
                commitComposition(editor: editor, punctuation: suffix)
                return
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
            // Resolve at delivery, after any candidate commit. Never infer from cached keystrokes.
            let decimal = value == "。" && !cursorInsidePair && panel != MigalaPanels.phrases
                && !state.privateInput && !editor.route.privateInput && editor.isCurrentDocument
                && editor.documentContextBeforeInput()?.unicodeScalars.last?.properties.generalCategory == .decimalNumber
            commitTextDirectly(decimal ? "." : value, editor: editor, cursorInsidePair: cursorInsidePair, triggerPrediction: false)

        case .openSettings, .nextInputMode, .dismissKeyboard, .voiceDown, .voiceHold, .voiceRelease, .voiceCancel, .voiceBootstrap:
            break
        }
    }

    // UITextDocumentProxy exposes logical line breaks, not visual wrapping.
    private func lineOffset(_ kind: EditKind, in editor: MigalaEditorClient) -> Int? {
        guard editor.selectedText()?.isEmpty != false else { return nil }
        let left = editor.documentContextBeforeInput() ?? ""
        let column = left.reversed().prefix(while: { !$0.isNewline }).count
        if kind == .up {
            guard column < left.count else { return nil }
            let previous = left.dropLast(column + 1).reversed().prefix(while: { !$0.isNewline }).count
            return -(column + 1 + max(0, previous - column))
        }
        let right = editor.documentContextAfterInput() ?? ""
        let rest = right.prefix(while: { !$0.isNewline }).count
        guard rest < right.count else { return nil }
        let next = right.dropFirst(rest + 1).prefix(while: { !$0.isNewline }).count
        return rest + 1 + min(column, next)
    }

    private struct Punctuation {
        let text: String
        let cursorInsidePair: Bool
    }

    private func commitComposition(editor: MigalaEditorClient, enter: Bool = false, punctuation: Punctuation? = nil) {
        let fullPinyin = state.settings.chineseMode == .qwertyQuanpin
        if !(enter && fullPinyin), let first = state.composition.candidates.first {
            select(first, at: 0, punctuation: punctuation)
            return
        }
        let letters = state.composition.preedit.filter { $0.isLetter }
        let session = state.sessionId
        invalidateComposition(clearContext: false)
        if fullPinyin && !letters.isEmpty {
            let confirmed = commitTextDirectly(letters, editor: editor, triggerPrediction: false)
            if punctuation != nil && !confirmed {
                if session == state.sessionId { showNotice("未确认输入，请检查原文并重按标点") }
                return
            }
        }
        if let punctuation, session == state.sessionId, editor.isCurrentDocument, !editor.route.privateInput {
            acceptInOrder(.text(punctuation.text, cursorInsidePair: punctuation.cursorInsidePair))
        }
    }

    private func select(_ candidate: Candidate, at index: Int, mixed: String? = nil, punctuation: Punctuation? = nil) {
        guard let editor, editor.route.allowChinese, !editor.route.privateInput else { return }
        runEngineMutation(mixed: mixed, selection: true, punctuation: punctuation) { [weak self] native in
            guard let resolved = self?.resolveNativeCandidateIndex(uiIndex: index, candidate: candidate) else { return false }
            return native.selectCandidateDeferred(resolved)
        }
    }

    // MARK: - Internal Engine & Prediction Pipeline

    private func switchToPanel(_ target: String) {
        guard let editor else { return }
        if editor.route.privateInput && (target == MigalaPanels.phrases || target == MigalaPanels.edit) { return }
        if MigalaPanels.isChinese(target) && (!editor.route.allowChinese || editor.route.privateInput) { return }
        let resolved = MigalaPanels.isChinese(target) ? state.settings.chineseMode.panelId : target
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
        awaitingReadablePosition = false
        selecting = false
        hasSelectedSegment = false
        segmentsConfirmed = true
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
        let confirmed = insert(rawText, into: editor)
        state.predictions = []
        state.aiPromotedText = nil

        if confirmed && editor.route.allowChinese && canLearn {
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

        var confirmed = pendingEdits.isEmpty
        if !prefix.isEmpty && chosen.text != prefix {
            for _ in 0..<prefix.count { deleteBackward(editor) }
            confirmed = insert(chosen.text, into: editor) && confirmed
            guard confirmed else {
                showNotice("未确认输入，请检查原文")
                return
            }
            if editor.route.allowChinese && canLearn {
                if rollingContext.hasSuffix(prefix) { rollingContext.removeLast(prefix.count) }
                syncEditedContext(String((rollingContext + chosen.text).suffix(Self.maxRollingContext)))
            }
        }

        if confirmed && canLearn && (index > 0 || chosen.text.count >= 2) {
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
                guard self.editor?.isCurrentDocument == true, self.isEnglishSuggestEligible else {
                    self.clearEnglishComposition(publishNow: true)
                    return
                }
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

    @discardableResult private func commitTextDirectly(
        _ value: String,
        editor: MigalaEditorClient,
        cursorInsidePair: Bool = false,
        triggerPrediction: Bool
    ) -> Bool {
        let confirmed = insert(value, into: editor)
        if confirmed && cursorInsidePair && value.count >= 2 {
            performHostOperation(editor) { editor.adjustTextPosition(byCharacterOffset: -(value.count / 2)) }
        }
        state.predictions = []
        state.aiPromotedText = nil

        if confirmed && editor.route.allowChinese && canLearn && !cursorInsidePair {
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
                if allowAi, let excluded = native.predictionExclusions(context: ctxSnapshot),
                   let syncOut = self.reranker?.predictWithSyncWindow(
                    committedContext: ctxSnapshot,
                    seeds: seeds,
                    excluded: excluded,
                    limit: 10,
                    syncBudgetMs: 10,
                    onAsyncLate: { [weak self] _, lateOut in
                        self?.postToMain {
                            self?.applyLatePrediction(lateOut, revision: compRev, request: request, context: ctxSnapshot)
                        }
                    }
                ) {
                    finalPreds = syncOut.predictions
                    promotedText = syncOut.promoted ? syncOut.predictions.first : nil
                }
                self.postToMain {
                    guard self.compositionRevision == compRev, !self.state.composition.active else { return }
                    guard self.predictionRequest == request, self.rollingContext == ctxSnapshot,
                          let editor = self.editor, let position = self.position, Position(editor) == position else { return }
                    self.state.predictions = finalPreds
                    self.state.aiPromotedText = promotedText
                    self.publish()
                }
            }
        }
        publish()
        return confirmed
    }

    // Late results may only refine the list published by this confirmed edit.
    // The request can still be current while the editor rejects or truncates a write.
    private func applyLatePrediction(_ outcome: NeuralRerankerSession.PredictionOutcome,
                                     revision: Int64, request: Int64, context: String) {
        guard compositionRevision == revision, predictionRequest == request,
              state.aiModelActive, !state.composition.active, !state.predictions.isEmpty,
              rollingContext == context, let editor, editor.isCurrentDocument,
              editor.route.allowChinese, let position, Position(editor) == position else { return }
        state.predictions = outcome.predictions
        state.aiPromotedText = outcome.promoted ? outcome.predictions.first : nil
        publish()
    }

    private func reportEngineFailure(_ revision: Int64) {
        postToMain { [weak self] in
            guard let self, self.activeMutation == revision else { return }
            self.showNotice("输入引擎暂不可用，请重新按键")
            self.completeMutation(revision)
        }
    }

    private func runEngineMutation(
        mixed: String? = nil,
        selection: Bool = false,
        code: Bool = false,
        punctuation: Punctuation? = nil,
        _ block: @escaping (MigalaCoreBridge) -> Bool
    ) {
        let rev = desiredSchemeRevision
        let mode = state.settings.chineseMode
        let fuzzy = state.settings.fuzzyFlags
        let compRev = nextCompositionRevision()
        let ctx = rollingContext
        let allowAi = state.aiModelActive
        let request = predictionRequest
        let allowLearning = canLearn
        extendingCode = code
        selecting = selection
        activeMutation = compRev
        if !state.decoding { publish() }

        worker.async { [weak self] in
            guard let self else { return }
            guard let native = self.prepareEngineOnWorker(schemeRevision: rev, mode: mode, fuzzy: fuzzy) else {
                self.reportEngineFailure(compRev)
                return
            }
            let prepared = !selection || native.checkpoint()
            var applied = prepared && block(native)
            var snapshot = native.snapshot()
            if selection && prepared && (!applied || snapshot == nil || (mixed != nil && snapshot?.composition.active == true)) {
                native.settle(keep: false)
                snapshot = native.snapshot()
                applied = false
            }
            if selection && applied && snapshot?.committedText == nil {
                native.settle(keep: true)
            }
            guard let snap = snapshot else {
                self.engine?.close()
                self.engine = nil
                self.reportEngineFailure(compRev)
                return
            }
            // A failed operation can still supersede a pending render. Publish the current composition without replaying its last commit.
            let result: MigalaEngineSnapshot
            if !applied {
                if mixed != nil || selection {
                    let message = mixed.map { "\($0) 未输入，补全后重选" } ?? "候选已更新，请重新选词"
                    self.postToMain {
                        if self.compositionRevision == compRev { self.showNotice(message) }
                    }
                }
                result = MigalaEngineSnapshot(composition: snap.composition)
            } else if snap.action == "DirectPunctuation" {
                result = MigalaEngineSnapshot(composition: snap.composition, committedText: "，")
            } else {
                result = snap
            }
            self.deliverSnapshotFromWorker(result, compRev: compRev, context: ctx, allowAi: allowAi,
                predictionRequest: mixed == nil && punctuation == nil ? request : nil,
                completesMutation: true, allowLearning: allowLearning,
                mixed: applied ? mixed : nil, punctuation: applied ? punctuation : nil)
        }
    }

    private func resolveNativeCandidateIndex(uiIndex: Int, candidate: Candidate) -> Int? {
        if rawEngineCandidates.indices.contains(uiIndex), rawEngineCandidates[uiIndex] == candidate { return uiIndex }
        var match: Int?
        for (index, item) in rawEngineCandidates.enumerated() where item.text == candidate.text &&
            item.pinyin == candidate.pinyin && item.consumedSyllables == candidate.consumedSyllables &&
            item.consumedUnits == candidate.consumedUnits {
            if match != nil { return nil }
            match = index
        }
        return match
    }

    private func deliverSnapshotFromWorker(
        _ snap: MigalaEngineSnapshot,
        compRev: Int64,
        context: String,
        allowAi: Bool,
        predictionRequest: Int64? = nil,
        completesMutation: Bool = false,
        allowLearning: Bool = false,
        mixed: String? = nil,
        punctuation: Punctuation? = nil
    ) {
        rawEngineCandidates = snap.composition.candidates
        var effectiveComp = snap.composition
        var promotedText: String?
        var nextContext = context
        if let committed = snap.committedText, !committed.isEmpty {
            nextContext = String((nextContext + committed).suffix(Self.maxRollingContext))
            engine?.setContext(mixed == nil ? nextContext : nil)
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
            // The core validates the trailing scalar, including supplementary Han.
            if let native = engine {
                let seeds = native.stage1Predictions(context: nextContext, limit: 10)
                postCommitPredictions = seeds
                if allowAi && !seeds.isEmpty, let excluded = native.predictionExclusions(context: nextContext),
                   let syncPred = reranker?.predictWithSyncWindow(
                    committedContext: nextContext,
                    seeds: seeds,
                    excluded: excluded,
                    limit: 10,
                    syncBudgetMs: 10,
                    onAsyncLate: { [weak self, nextContext] _, latePred in
                        self?.postToMain {
                            self?.applyLatePrediction(latePred, revision: compRev, request: predictionRequest, context: nextContext)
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
            guard self.editor?.isCurrentDocument == true else {
                if self.selecting { self.recoverComposition(at: self.position) }
                return
            }
            guard let editor = self.editor, editor.route.allowChinese, !editor.route.privateInput else {
                self.retirePosition(nil)
                return
            }
            if let committedToInsert, !committedToInsert.isEmpty {
                guard self.validatePosition() else { return }
                if self.selecting {
                    self.worker.async { [weak self] in self?.engine?.settle(keep: true) }
                    self.selecting = false
                }
                let origin = self.position
                let value = committedToInsert + (mixed ?? "")
                let confirmed = self.insert(value, into: editor, mixed: mixed != nil)
                guard self.compositionRevision == compRev, editor.isCurrentDocument else { return }
                if mixed != nil { self.rollingContext = "" }
                let eligible = confirmed && allowLearning && editor.route.allowChinese && self.canLearn
                let completeReadback = self.segmentsConfirmed && eligible
                if effectiveComp.active { self.state.partialSelectionId &+= 1 }
                self.hasSelectedSegment = effectiveComp.active
                self.segmentsConfirmed = !effectiveComp.active || completeReadback
                if completeReadback {
                    self.rollingContext = mixed == nil ? String((self.rollingContext + committedToInsert).suffix(Self.maxRollingContext)) : ""
                    if let phrase = snap.completedPhrase, let reading = snap.deferredReading {
                        self.worker.async { [weak self] in
                            self?.engine?.learn(word: phrase, pinyin: reading)
                        }
                    }
                } else {
                    if let predictionRequest, self.predictionRequest == predictionRequest {
                        self.predictionRevision &+= 1
                    }
                    let previous = self.rollingContext
                    self.worker.async { [weak self] in self?.engine?.setContext(previous) }
                    postCommitPredictions = []
                    promotedText = nil
                }
                if let punctuation, !editor.route.privateInput {
                    guard confirmed || (self.position == origin && self.pendingEdits.last?.expected != nil) else {
                        self.state.composition = effectiveComp
                        self.showNotice("输入位置已变化，请检查原文并重按标点")
                        return
                    }
                    // Resolve from the actual selected segment, even when the host lags behind it.
                    let decimal = punctuation.text == "。" && !punctuation.cursorInsidePair && confirmed &&
                        committedToInsert.unicodeScalars.last?.properties.generalCategory == .decimalNumber
                    self.state.composition = effectiveComp
                    self.commitTextDirectly(decimal ? "." : punctuation.text, editor: editor,
                                            cursorInsidePair: punctuation.cursorInsidePair, triggerPrediction: false)
                    return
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
        guard engineMode == mode || native.setMode(mode),
              engineFuzzyFlags == fuzzy || native.setFuzzy(fuzzy) else {
            native.close()
            engine = nil
            return nil
        }
        engineMode = mode
        engineFuzzyFlags = fuzzy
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

    private func showNotice(_ message: String) {
        state.notice = message
        state.noticeId &+= 1
        publish()
    }

    private func publish() {
        if panel == MigalaPanels.english || MigalaPanels.isChinese(panel) {
            state.englishSymbols = panel == MigalaPanels.english
        }
        state.decoding = activeMutation != nil || !pendingActions.isEmpty
        if publishedPredictionRevision != predictionRevision || lastPredictions != state.predictions {
            publishedPredictionRevision = predictionRevision
            state.predictionId &+= 1
            lastPredictions = state.predictions
        }
        // A late score change can reorder candidates for the same input.
        if lastComposition.preedit != state.composition.preedit || lastComposition.locks != state.composition.locks ||
            lastComposition.focusSlot != state.composition.focusSlot || lastComposition.boundaries != state.composition.boundaries {
            state.inputVersion &+= 1
            lastComposition = state.composition
        }
        onRender(panel, state)
    }
}

public extension MigalaEditorClient {
    var isCurrentDocument: Bool { true }
    var hasClipboardAccess: Bool { false }
}
