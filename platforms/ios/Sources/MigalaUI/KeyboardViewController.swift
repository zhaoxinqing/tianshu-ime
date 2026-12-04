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
    private lazy var dictationStore = PendingDictationStore(container: container)
    private var previewDocumentID: UUID?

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
            self?.handleInputModeList(from: fromView, with: event)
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

    open override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        previewDocumentID = nil
        coordinator.finish()
        rerankerSession.trimMemory()
    }

    open override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        rerankerSession.trimMemory()
    }

    open override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let previewDocumentID, previewDocumentID != textDocumentProxy.documentIdentifier {
            closeDictationPanel()
        }
        coordinator?.textDidChangeExternally()
    }

    private func handleKeyboardAction(_ action: KeyboardAction) {
        switch action {
        case .dismissKeyboard:
            dismissKeyboard()
        case .nextInputMode:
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
            openDictationPanel()
        case .insertDictation:
            consumeDictation(insert: true)
        case .discardDictation:
            consumeDictation(insert: false)
        case .closeDictation:
            closeDictationPanel()
        default:
            coordinator.accept(action)
        }
    }

    private func openDictationPanel() {
        guard view.window != nil, coordinator.permitsVoice else { return }
        previewDocumentID = textDocumentProxy.documentIdentifier
        guard hasFullAccess, container.isSharedContainer else {
            coordinator.showDictationPanel(.message("请在天枢主 App 听写。要返回天枢键盘插入结果，请开启「允许完全访问」。也可切到苹果键盘使用系统听写。"))
            return
        }
        do {
            if let result = try dictationStore.pending() {
                coordinator.showDictationPanel(.result(result))
            } else {
                coordinator.showDictationPanel(.message("请手动打开天枢主 App，点「开始听写」。完成后返回当前输入框，再点这个听写键插入。也可切到苹果键盘使用系统听写。"))
            }
        } catch {
            coordinator.showDictationPanel(.message("暂时无法读取听写结果，请检查天枢键盘的「允许完全访问」后重试。"))
        }
    }

    private func consumeDictation(insert: Bool) {
        guard view.window != nil, coordinator.permitsVoice, hasFullAccess,
              previewDocumentID == textDocumentProxy.documentIdentifier,
              case .some(.result(let preview)) = coordinator.state.dictationPanel else {
            closeDictationPanel()
            return
        }
        do {
            guard let result = try dictationStore.take(id: preview.id) else {
                coordinator.showDictationPanel(.message("这条听写结果已变更、已用或超时。返回键盘后再打开听写查看。"))
                return
            }
            if insert { coordinator.commitDictation(result.text) }
            closeDictationPanel()
        } catch {
            coordinator.showDictationPanel(.message("暂时无法取用听写结果，请返回键盘后重试。"))
        }
    }

    private func closeDictationPanel() {
        previewDocumentID = nil
        coordinator.showDictationPanel(nil)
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
