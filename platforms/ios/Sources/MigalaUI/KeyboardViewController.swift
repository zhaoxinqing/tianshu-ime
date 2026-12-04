import Foundation
import MigalaCoreKit

#if canImport(UIKit) && os(iOS)
import UIKit

/// Adapts iOS `UITextDocumentProxy` to `MigalaEditorClient`, enforcing password/private field privacy isolation.
public final class TextDocumentProxyAdapter: MigalaEditorClient {
    private weak var controller: UIInputViewController?

    public init(controller: UIInputViewController) {
        self.controller = controller
    }

    public var route: EditorRoute {
        guard let proxy = controller?.textDocumentProxy else {
            return EditorRoute()
        }
        let isPrivate = (proxy.isSecureTextEntry == true)
        let kbType = proxy.keyboardType ?? .default

        let panel: String
        let allowChinese: Bool
        switch kbType {
        case .numberPad, .decimalPad, .phonePad, .numbersAndPunctuation:
            panel = MigalaPanels.number
            allowChinese = !isPrivate && kbType == .numbersAndPunctuation
        case .asciiCapable, .URL, .emailAddress, .twitter, .webSearch:
            panel = isPrivate ? MigalaPanels.english : (kbType == .webSearch ? MigalaPanels.chinese : MigalaPanels.english)
            allowChinese = !isPrivate
        default:
            panel = isPrivate ? MigalaPanels.english : MigalaPanels.chinese
            allowChinese = !isPrivate
        }

        let enterLabel: String
        switch proxy.returnKeyType ?? .default {
        case .go: enterLabel = "前往"
        case .google, .search, .yahoo: enterLabel = "搜索"
        case .join: enterLabel = "加入"
        case .next: enterLabel = "下一项"
        case .route: enterLabel = "路线"
        case .send: enterLabel = "发送"
        case .done: enterLabel = "完成"
        case .continue: enterLabel = "继续"
        default: enterLabel = "换行"
        }

        return EditorRoute(
            panel: panel,
            enterLabel: enterLabel,
            allowChinese: allowChinese,
            allowLearning: !isPrivate,
            privateInput: isPrivate
        )
    }

    public func documentContextBeforeInput() -> String? {
        controller?.textDocumentProxy.documentContextBeforeInput
    }

    public func documentContextAfterInput() -> String? {
        controller?.textDocumentProxy.documentContextAfterInput
    }

    public func selectedText() -> String? {
        controller?.textDocumentProxy.selectedText
    }

    public func insertText(_ text: String) {
        controller?.textDocumentProxy.insertText(text)
    }

    public func deleteBackward() {
        controller?.textDocumentProxy.deleteBackward()
    }

    public func adjustTextPosition(byCharacterOffset offset: Int) {
        controller?.textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
    }

    public func performEdit(_ kind: EditKind) {
        guard let proxy = controller?.textDocumentProxy else { return }
        switch kind {
        case .left:
            proxy.adjustTextPosition(byCharacterOffset: -1)
        case .right:
            proxy.adjustTextPosition(byCharacterOffset: 1)
        case .up, .lineStart:
            let count = proxy.documentContextBeforeInput?.components(separatedBy: "\n").last?.count ?? 0
            if count > 0 { proxy.adjustTextPosition(byCharacterOffset: -count) }
        case .down, .lineEnd:
            let count = proxy.documentContextAfterInput?.components(separatedBy: "\n").first?.count ?? 0
            if count > 0 { proxy.adjustTextPosition(byCharacterOffset: count) }
        case .selectAll:
            break
        case .copy:
            if let sel = proxy.selectedText, !sel.isEmpty {
                UIPasteboard.general.string = sel
            }
        case .cut:
            if let sel = proxy.selectedText, !sel.isEmpty {
                UIPasteboard.general.string = sel
                proxy.deleteBackward()
            }
        case .paste:
            if let str = UIPasteboard.general.string, !str.isEmpty {
                proxy.insertText(str)
            }
        }
    }
}

/// Production iOS Custom Keyboard Extension controller (`UIInputViewController`).
open class MigalaKeyboardViewController: UIInputViewController {
    private lazy var container = AppGroupContainer()
    private lazy var preferences = ImePreferences()
    private lazy var assetStore = LocalAssetStore(container: container) { [weak self] in
        if let bundleURL = Bundle.main.url(forResource: "migala3", withExtension: "json"),
           let str = try? String(contentsOf: bundleURL, encoding: .utf8) {
            return str
        }
        if let fallback = self?.container.bundledSchemeFallbackURL,
           let str = try? String(contentsOf: fallback, encoding: .utf8) {
            return str
        }
        return #"{"schemeId":"migala3","displayName":"天枢双拼","version":1,"zeroInitialKey":"2","initials":{"2":["b","c"],"3":["d","f","ch"],"4":["g","h","r"],"5":["j","k","l"],"6":["m","n"],"7":["p","q","s"],"8":["t","zh","sh"],"9":["w","x","y","z"]},"finals":{"1":["ong","ou","ing"],"2":["a","iang","ai"],"3":["e","ve","ue","er","en"],"4":["i","ia","uang","ie"],"5":["ang","an"],"6":["o","in","uo","iong","ui"],"7":["ao","uan"],"8":["un","iu","eng","u","v","ei"],"9":["ian","ua","uai","iao"]}}"#
    }
    private lazy var rerankerStore = TextRerankerModelStore(root: container.textRerankerModelsRoot)
    private lazy var rerankerSession = NeuralRerankerSession(activeModelProvider: { [weak self] in
        self?.rerankerStore.active()
    })

    private let canvasView = KeyboardCanvasView(frame: .zero)
    private var heightConstraint: NSLayoutConstraint?
    private var proxyAdapter: TextDocumentProxyAdapter!
    private var coordinator: InputSessionCoordinator!
    private lazy var voiceIpc = VoiceIpcBus(container: container)
    private var voiceTimer: Timer?
    private var voiceSession: VoiceSession?

    private struct VoiceSession {
        let id: UUID
        let windowID: UUID
        let documentID: UUID
        let contextBefore: String?
        let contextAfter: String?
        let selection: String?
        let hold: Bool
        let started: TimeInterval
        var deadline: TimeInterval
        var lastRenew: TimeInterval
        var released = false
    }

    private var darwinTokens: [(String, UUID)] = []

    open override func viewDidLoad() {
        super.viewDidLoad()
        provisionStaticAssetsIfNeeded()

        proxyAdapter = TextDocumentProxyAdapter(controller: self)
        coordinator = InputSessionCoordinator(
            engineFactory: { [weak self] in
                guard let self else { return nil }
                let schemeJson = try? self.assetStore.currentScheme().json
                return MigalaCoreBridge(
                    dictPath: self.container.sysDictURL.path,
                    userDictPath: self.container.userDictURL.path,
                    schemeJson: schemeJson
                )
            },
            schemeProvider: { [weak self] in try? self?.assetStore.currentScheme() },
            reranker: rerankerSession,
            onRender: { [weak self] panel, state in
                guard let self else { return }
                let dark = self.traitCollection.userInterfaceStyle == .dark
                self.canvasView.update(panel: panel, state: state, darkMode: dark)
                self.updateKeyboardHeight(percent: state.settings.heightPercent)
            }
        )

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(canvasView)
        let baseH = (KeyboardLayoutEngine.defaultHeaderPt + KeyboardLayoutEngine.defaultBodyPt)
        let hc = canvasView.heightAnchor.constraint(equalToConstant: baseH)
        hc.priority = UILayoutPriority(999)
        heightConstraint = hc
        NSLayoutConstraint.activate([
            canvasView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvasView.topAnchor.constraint(equalTo: view.topAnchor),
            canvasView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hc,
        ])

        canvasView.onNextInputModeTouch = { [weak self] fromView, event in
            guard let self else { return }
            self.cancelDictation()
            self.handleInputModeList(from: fromView, with: event)
        }
        canvasView.onAction = { [weak self] action in
            self?.handleKeyboardAction(action)
        }

        registerCrossProcessObservers()
        coordinator.applySettings(preferences.settings())
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        coordinator.applySettings(preferences.settings())
        coordinator.start(
            editor: proxyAdapter,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelDictation()
        coordinator.finish()
        rerankerSession.trimMemory()
    }

    open override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        cancelDictation()
        rerankerSession.trimMemory()
    }

    open override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if voiceSession != nil { cancelDictation() }
        coordinator?.textDidChangeExternally()
    }

    open override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        if voiceSession != nil { cancelDictation() }
    }

    private func handleKeyboardAction(_ action: KeyboardAction) {
        switch action {
        case .dismissKeyboard:
            cancelDictation()
            dismissKeyboard()
        case .nextInputMode:
            cancelDictation()
            advanceToNextInputMode()
        case .togglePinyin:
            let next = preferences.settings().chineseMode.next()
            preferences.setChineseMode(next)
            coordinator.applySettings(preferences.settings())
        case .setMode(let mode):
            preferences.setChineseMode(mode)
            coordinator.applySettings(preferences.settings())
        case .setOneHanded(let mode):
            preferences.setOneHanded(mode)
            coordinator.applySettings(preferences.settings())
        case .showDictation:
            startDictation(hold: false)
        case .holdDictation:
            startDictation(hold: true)
        case .finishDictation:
            finishDictation()
        case .cancelDictation:
            cancelDictation()
        case .stopDictationWindow:
            stopDictationWindow()
        default:
            coordinator.accept(action)
        }
    }

    private func startDictation(hold: Bool) {
        guard voiceSession == nil, view.window != nil, coordinator.permitsVoice else { return }
        guard hasFullAccess, container.isSharedContainer else {
            coordinator.showDictationPanel(.message("请开启天枢键盘的「允许完全访问」，再到天枢主 App 开启听写会话。"))
            return
        }
        do {
            let state = try voiceIpc.current()
            guard let window = state.window, window.isReady(), !state.stopRequested else {
                let hint = "请打开天枢主 App，点「开启 3 分钟键盘听写」，再切回输入框。"
                coordinator.showDictationPanel(.message([state.error, hint].compactMap { $0 }.joined(separator: "\n")))
                return
            }
            let id = UUID()
            try voiceIpc.begin(window: window.id, request: id)
            let now = ProcessInfo.processInfo.systemUptime
            let proxy = textDocumentProxy
            voiceSession = .init(
                id: id, windowID: window.id, documentID: proxy.documentIdentifier,
                contextBefore: proxy.documentContextBeforeInput, contextAfter: proxy.documentContextAfterInput,
                selection: proxy.selectedText, hold: hold, started: now,
                deadline: min(now + VoiceIpcBus.maxRecordingSeconds, window.deadline), lastRenew: now
            )
            coordinator.showDictationPanel(.preparing)
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDictation() }
            }
            voiceTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } catch VoiceIpcBus.IPCError.busy {
            coordinator.showDictationPanel(.message("另一条听写正在结束，请稍后重试。"))
        } catch {
            coordinator.showDictationPanel(.message("暂时无法连接天枢听写会话，请重试。"))
        }
    }

    private func finishDictation() {
        guard var session = voiceSession, !session.released else { return }
        guard isCurrentDocument(session) else {
            cancelDictation()
            return
        }
        // Stop accepting lease renewals as soon as the user releases the key.
        session.released = true
        session.deadline = ProcessInfo.processInfo.systemUptime + 4
        voiceSession = session
        coordinator.showDictationPanel(.finishing)
        updateDictation()
    }

    private func updateDictation() {
        guard var session = voiceSession else { return }
        guard isCurrentDocument(session) else { cancelDictation(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < session.deadline else {
            cancelDictation(message: "本次听写已超时，请重试。")
            return
        }
        do {
            let state = try voiceIpc.current()
            guard let window = state.window, window.id == session.windowID,
                  window.isAlive(at: ProcessInfo.processInfo.systemUptime), !state.stopRequested else {
                cancelDictation(message: state.error ?? "听写会话已关闭，请到天枢主 App 重新开启。")
                return
            }
            guard let request = state.request, request.id == session.id else {
                cancelDictation(message: "本次听写已结束，请重试。")
                return
            }
            switch request.phase {
            case .recording:
                if session.released {
                    _ = try voiceIpc.release(request: session.id)
                } else if now - session.lastRenew >= 0.35 {
                    if try voiceIpc.renew(request: session.id) {
                        session.lastRenew = now
                        voiceSession = session
                    }
                }
                if !session.released {
                    if request.capturing {
                        let panel = KeyboardDictationPanel.recording(hold: session.hold)
                        if coordinator.state.dictationPanel != panel { coordinator.showDictationPanel(panel) }
                    } else if now - session.started > 2 {
                        cancelDictation(message: "听写会话启动超时，请重试。")
                    }
                }
            case .released:
                break
            case .failed, .result:
                guard let result = try voiceIpc.take(request: session.id) else { return }
                cancelDictation(message: result.phase == .failed ? result.text : nil)
                if session.released, result.phase == .result, let text = result.text, canCommitDictation(session) {
                    coordinator.commitDictation(text)
                }
            }
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            return
        } catch {
            cancelDictation(message: "听写会话通信失败，请重试。")
        }
    }

    private func isCurrentDocument(_ session: VoiceSession) -> Bool {
        view.window != nil && coordinator.permitsVoice && hasFullAccess
            && textDocumentProxy.documentIdentifier == session.documentID
    }

    private func canCommitDictation(_ session: VoiceSession) -> Bool {
        guard isCurrentDocument(session) else { return false }
        let proxy = textDocumentProxy
        return proxy.documentContextBeforeInput == session.contextBefore
            && proxy.documentContextAfterInput == session.contextAfter
            && proxy.selectedText == session.selection
    }

    private func cancelDictation(message: String? = nil) {
        voiceTimer?.invalidate()
        voiceTimer = nil
        if let id = voiceSession?.id { try? voiceIpc.cancel(request: id) }
        voiceSession = nil
        if coordinator?.state.dictationPanel != nil || message != nil {
            coordinator?.showDictationPanel(message.map(KeyboardDictationPanel.message))
        }
    }

    private func stopDictationWindow() {
        guard let id = voiceSession?.windowID else { return }
        do {
            try voiceIpc.requestStop(window: id)
            cancelDictation()
        } catch {
            cancelDictation(message: "暂时无法关闭会话，请到天枢主 App 点「关闭听写会话」。")
        }
    }

    private func updateKeyboardHeight(percent: Int) {
        let baseH = KeyboardLayoutEngine.defaultHeaderPt + KeyboardLayoutEngine.defaultBodyPt
        let scaled = round(baseH * CGFloat(min(max(percent, 75), 130)) / 100.0)
        if heightConstraint?.constant != scaled {
            heightConstraint?.constant = scaled
        }
    }

    private func provisionStaticAssetsIfNeeded() {
        let bundledDict = Bundle.main.url(forResource: "sys_dict", withExtension: "bin")
        let bundledScheme = Bundle.main.url(forResource: "migala3", withExtension: "json")
        _ = try? container.ensureStaticAssetsInstalled(bundledDictURL: bundledDict, bundledSchemeURL: bundledScheme)
    }

    private func registerCrossProcessObservers() {
        let t1 = DarwinNotifier.shared.observe(DarwinNotifier.prefsChanged) { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.coordinator.applySettings(self.preferences.settings())
            }
        }
        let t2 = DarwinNotifier.shared.observe(DarwinNotifier.schemeChanged) { [weak self] in
            DispatchQueue.main.async { self?.coordinator.reloadScheme() }
        }
        let t3 = DarwinNotifier.shared.observe(DarwinNotifier.userDictChanged) { [weak self] in
            DispatchQueue.main.async { self?.coordinator.refreshUserDictionary() }
        }
        let t4 = DarwinNotifier.shared.observe(DarwinNotifier.rerankerChanged) { [weak self] in
            DispatchQueue.main.async { self?.rerankerSession.reloadModel() }
        }
        darwinTokens = [
            (DarwinNotifier.prefsChanged, t1),
            (DarwinNotifier.schemeChanged, t2),
            (DarwinNotifier.userDictChanged, t3),
            (DarwinNotifier.rerankerChanged, t4),
        ]
    }

    deinit {
        for (name, tok) in darwinTokens {
            DarwinNotifier.shared.removeObserver(name: name, token: tok)
        }
    }

}
#endif
