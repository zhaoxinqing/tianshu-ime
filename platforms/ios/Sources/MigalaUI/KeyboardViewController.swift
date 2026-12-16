import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

public enum HostAppOpening {
    public static func open(primary: (@escaping (Bool) -> Void) -> Void, fallback: @escaping () -> Void) {
        primary { opened in
            if !opened { fallback() }
        }
    }
}

public enum KeyboardHostPolicy {
    public static func accepts(_ action: KeyboardAction, currentDocument: Bool) -> Bool {
        currentDocument || action == .openSettings || action == .dismissKeyboard || action == .nextInputMode
    }

    public static func lineEdgeOffset(_ kind: EditKind, context: String?) -> Int {
        guard let context else { return 0 }
        switch kind {
        case .lineStart: return -context.reversed().prefix { !$0.isNewline }.count
        case .lineEnd: return context.prefix { !$0.isNewline }.count
        default: return 0
        }
    }

    public static func defaultScheme(container: AppGroupContainer, bundleURL: URL?) -> String {
        if let bundleURL,
           let str = try? String(contentsOf: bundleURL, encoding: .utf8) {
            return str
        }
        if let str = try? String(contentsOf: container.bundledSchemeFallbackURL, encoding: .utf8) {
            return str
        }
        return #"{"schemeId":"migala3","displayName":"米旮旯3","version":1,"zeroInitialKey":"2","initials":{"2":["b","c"],"3":["d","f","ch"],"4":["g","h","r"],"5":["j","k","l"],"6":["m","n"],"7":["p","q","s"],"8":["t","zh","sh"],"9":["w","x","y","z"]},"finals":{"1":["ong","ou","ing"],"2":["a","iang","ai"],"3":["e","ve","ue","er","en"],"4":["i","ia","uang","ie"],"5":["ang","an"],"6":["o","in","uo","iong","ui"],"7":["ao","uan"],"8":["un","iu","eng","u","v","ei"],"9":["ian","ua","uai","iao"]}}"#
    }

    public static func openEngine(container: AppGroupContainer, assets: LocalAssetStore,
                                  dictionary: URL?, scheme: URL?) -> MigalaCoreBridge? {
        do {
            let path = try container.ensureStaticAssetsInstalled(bundledDictURL: dictionary, bundledSchemeURL: scheme)
            return try MigalaCoreBridge(dictPath: path.path, userDictPath: container.userDictURL.path,
                                        schemeJson: assets.currentScheme().json)
        } catch {
            return nil
        }
    }
}

#if canImport(UIKit) && os(iOS)
#if canImport(AppIntents)
import AppIntents
#endif
import SwiftUI
import UIKit

/// Adapts iOS `UITextDocumentProxy` to `MigalaEditorClient`, enforcing password/private field privacy isolation.
public final class TextDocumentProxyAdapter: MigalaEditorClient {
    private weak var controller: UIInputViewController?
    fileprivate var document: UUID?
    public var isCurrentDocument: Bool {
        guard let document else { return false }
        return controller?.textDocumentProxy.documentIdentifier == document
    }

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
        guard let document, let proxy = controller?.textDocumentProxy,
              proxy.documentIdentifier == document, proxy.isSecureTextEntry != true else { return }
        proxy.adjustTextPosition(byCharacterOffset: offset)
    }

    public var hasClipboardAccess: Bool { controller?.hasFullAccess == true }

    public func performEdit(_ kind: EditKind) {
        guard isCurrentDocument, let proxy = controller?.textDocumentProxy, proxy.isSecureTextEntry != true else { return }
        switch kind {
        case .left:
            proxy.adjustTextPosition(byCharacterOffset: -1)
        case .right:
            proxy.adjustTextPosition(byCharacterOffset: 1)
        case .lineStart, .lineEnd:
            let context = kind == .lineStart ? proxy.documentContextBeforeInput : proxy.documentContextAfterInput
            let offset = KeyboardHostPolicy.lineEdgeOffset(kind, context: context)
            if offset != 0 { proxy.adjustTextPosition(byCharacterOffset: offset) }
        case .up, .down, .selectAll: // Handled by InputSessionCoordinator.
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
/// Respects the 60–70 MB Jetsam ceiling (`< 30 MB` dirty RAM) and powers Jump-Free Speech Recognition (`不跳转语音识别`).
open class MigalaKeyboardViewController: UIInputViewController {
    private lazy var container = AppGroupContainer()
    private lazy var preferences = ImePreferences()
    private lazy var assetStore = LocalAssetStore(container: container) { [container] in
        KeyboardHostPolicy.defaultScheme(container: container, bundleURL: Bundle.main.url(forResource: "migala3", withExtension: "json"))
    }
    private lazy var rerankerStore = TextRerankerModelStore(root: container.textRerankerModelsRoot)
    private lazy var rerankerSession = NeuralRerankerSession(activeModelProvider: { [weak self] in
        self?.rerankerStore.active()
    })

    private let canvasView = KeyboardCanvasView(frame: .zero)
    private var heightConstraint: NSLayoutConstraint?
    private var proxyAdapter: TextDocumentProxyAdapter!
    private var activeDocument: UUID?
    private var coordinator: InputSessionCoordinator!
    private var voiceClient: KeyboardVoiceClient!
    private var inKeyboardVoice: InKeyboardVoiceController!

    #if canImport(AppIntents)
    private var bootstrapIntentHost: UIViewController?
    #endif

    private var darwinTokens: [(String, UUID)] = []

    open override func viewDidLoad() {
        super.viewDidLoad()
        let worker = DispatchQueue(label: "org.zacard.migalaime.session-engine", qos: .userInteractive)
        let assets = assetStore
        let shared = container
        proxyAdapter = TextDocumentProxyAdapter(controller: self)
        let handleVoiceUiSnapshot: (KeyboardVoiceClient.UiSnapshot) -> Void = { [weak self] snap in
            self?.coordinator?.updateVoiceUi(
                status: snap.status,
                subtitle: snap.subtitle,
                engineBadge: snap.engineBadge,
                level: snap.level,
                recording: snap.recording,
                error: snap.isError,
                needsBootstrap: snap.needsBootstrap
            )
        }
        let handleVoiceSegment: (String, Bool) -> Void = { [weak self] text, _ in
            guard let self, self.activeDocument == self.textDocumentProxy.documentIdentifier else { return }
            self.coordinator?.commitDictation(text)
        }
        let handleBootstrapURL: (URL) -> Void = { [weak self] url in
            self?.openContainingAppURL(url)
        }

        voiceClient = KeyboardVoiceClient(
            ipc: VoiceIpcBus(container: container),
            hasFullAccess: { [weak self] in self?.hasFullAccess ?? false },
            isSharedContainerAvailable: { [weak self] in self?.container.isSharedContainer ?? false },
            onUiUpdate: handleVoiceUiSnapshot,
            onCommitSegment: handleVoiceSegment,
            onOpenBootstrapURL: handleBootstrapURL
        )

        inKeyboardVoice = InKeyboardVoiceController(
            container: container,
            hostView: canvasView,
            hasFullAccess: { [weak self] in self?.hasFullAccess ?? false },
            onUiUpdate: handleVoiceUiSnapshot,
            onCommitSegment: handleVoiceSegment,
            onOpenBootstrapURL: handleBootstrapURL
        )

        coordinator = InputSessionCoordinator(
            engineFactory: {
                KeyboardHostPolicy.openEngine(container: shared, assets: assets,
                    dictionary: Bundle.main.url(forResource: "sys_dict", withExtension: "bin"),
                    scheme: Bundle.main.url(forResource: "migala3", withExtension: "json"))
            },
            schemeProvider: { try? assets.currentScheme() },
            reranker: rerankerSession,
            worker: worker,
            onRender: { [weak self] panel, state in
                guard let self else { return }
                let dark = self.traitCollection.userInterfaceStyle == .dark
                self.canvasView.update(panel: panel, state: state, darkMode: dark)
                self.updateKeyboardHeight(percent: state.settings.heightPercent)
                self.syncIntentOverlays(state: state)
            },
            onVoiceTrigger: { [weak self] in
                self?.routeVoiceAction(.voice)
            }
        )

        coordinator.warmEngine()
        canvasView.beginCursorDrag = { [weak self] in self?.coordinator.beginCursorDrag() }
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
    }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        canvasView.layoutIfNeeded()
        syncIntentOverlays(state: coordinator?.state ?? KeyboardUiState())
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        activeDocument = textDocumentProxy.documentIdentifier
        proxyAdapter.document = activeDocument
        coordinator.start(
            editor: proxyAdapter,
            settings: preferences.settings(),
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        // KeyboardWebAudioCapture creates a WKWebView. Cold creation belongs
        // to the existing voice-start path, never the first typing frame.
        inKeyboardVoice.attachExistingCaptureIfAuthorized()
    }

    open override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        activeDocument = nil
        proxyAdapter.document = nil
        inKeyboardVoice.parkOnDisappear()
        voiceClient.cancelActiveSession()
        canvasView.finishInputView()
        coordinator.finish()
        rerankerSession.trimMemory()
    }

    open override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        inKeyboardVoice.evictOnMemoryWarning()
        rerankerSession.trimMemory()
    }

    private var isAnyVoiceSessionActive: Bool {
        inKeyboardVoice.isSessionActive || voiceClient.isSessionActive
    }

    private func cancelAllVoiceSessions() {
        inKeyboardVoice.cancelActiveSession()
        voiceClient.cancelActiveSession()
    }

    private func routeVoiceAction(_ action: KeyboardAction) {
        if inKeyboardVoice.isSessionActive {
            inKeyboardVoice.handle(action)
        } else if voiceClient.isSessionActive {
            voiceClient.handle(action)
        } else {
            inKeyboardVoice.handle(action)
        }
    }

    open override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        handleEditorChange()
    }

    open override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        handleEditorChange()
    }

    private func handleEditorChange() {
        guard activeDocument != nil else { return }
        if let activeDocument, activeDocument != textDocumentProxy.documentIdentifier {
            canvasView.finishInputView()
            cancelAllVoiceSessions()
            self.activeDocument = textDocumentProxy.documentIdentifier
            proxyAdapter.document = self.activeDocument
            coordinator.start(editor: proxyAdapter, needsInputModeSwitchKey: needsInputModeSwitchKey)
            return
        }
        if proxyAdapter.route.privateInput && isAnyVoiceSessionActive { cancelAllVoiceSessions() }
        coordinator?.textDidChangeExternally()
    }

    private func handleKeyboardAction(_ action: KeyboardAction) {
        guard KeyboardHostPolicy.accepts(action, currentDocument: proxyAdapter.isCurrentDocument) else { return }
        switch action {
        case .openSettings:
            cancelAllVoiceSessions()
            if let url = URL(string: "migalaime://settings") {
                openContainingAppURL(url)
            }
        case .dismissKeyboard:
            cancelAllVoiceSessions()
            dismissKeyboard()
        case .nextInputMode:
            advanceToNextInputMode()
        case .setMode(let mode):
            cancelAllVoiceSessions()
            preferences.setChineseMode(mode)
            coordinator.applySettings(preferences.settings())
            coordinator.accept(.switchPanel(mode.panelId))
        case .setOneHanded(let mode):
            preferences.setOneHanded(mode)
            coordinator.applySettings(preferences.settings())
        case .voice, .voiceDown, .voiceHold, .voiceRelease, .voiceCancel, .voiceBootstrap:
            guard coordinator.permitsVoice else { return }
            if action == .voice || action == .voiceHold {
                coordinator.accept(.clear)
            }
            routeVoiceAction(action)
        default:
            if isAnyVoiceSessionActive {
                cancelAllVoiceSessions()
            }
            coordinator.accept(action)
        }
    }

    /// Synchronizes the official one-tap permission overlay shown by the keyboard.
    private func syncIntentOverlays(state: KeyboardUiState) {
        #if canImport(AppIntents)
        // `一键激活` bootstrap button overlay (`OpenVoiceBootstrapIntent`, iOS 17+; iOS 16 uses responder-chain `openURL:`)
        if #available(iOS 17.0, *),
           state.voiceNeedsBootstrap,
           let bootRect = canvasView.bootstrapButtonFrame,
           bootRect.width > 10 {
            let overlay = BootstrapAppIntentOverlayView { [weak self] in
                self?.cancelAllVoiceSessions()
            }
            mountOverlay(overlay, into: &bootstrapIntentHost, frame: bootRect)
        } else {
            bootstrapIntentHost?.view.isHidden = true
        }
        #endif
    }

    #if canImport(AppIntents)
    private func mountOverlay<V: View>(_ rootView: V, into slot: inout UIViewController?, frame: CGRect) {
        if let host = slot as? UIHostingController<V> {
            host.rootView = rootView
            host.view.frame = frame
            host.view.isHidden = false
        } else {
            slot?.view.removeFromSuperview()
            slot?.removeFromParent()
            let host = UIHostingController(rootView: rootView)
            host.view.backgroundColor = .clear
            host.view.isOpaque = false
            host.view.frame = frame
            addChild(host)
            canvasView.addSubview(host.view)
            host.didMove(toParent: self)
            slot = host
        }
    }
    #endif

    private func updateKeyboardHeight(percent: Int) {
        let baseH = KeyboardLayoutEngine.defaultHeaderPt + KeyboardLayoutEngine.defaultBodyPt
        let scaled = round(baseH * CGFloat(min(max(percent, 75), 130)) / 100.0)
        if heightConstraint?.constant != scaled {
            heightConstraint?.constant = scaled
        }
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

    private func openContainingAppURL(_ url: URL) {
        HostAppOpening.open(primary: { completion in
            guard let context = extensionContext else {
                completion(false)
                return
            }
            context.open(url, completionHandler: completion)
        }, fallback: { [weak self] in
            DispatchQueue.main.async { self?.openThroughResponderChain(url) }
        })
    }

    private func openThroughResponderChain(_ url: URL) {
        // Modern `openURL:options:completionHandler:` responder-chain fallback for iOS 16/17
        let modernSel = sel_registerName("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: modernSel) {
                typealias OpenFn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                if let imp = current.method(for: modernSel) {
                    let fn = unsafeBitCast(imp, to: OpenFn.self)
                    fn(current, modernSel, url as NSURL, [:] as NSDictionary, nil)
                }
                return
            }
            responder = current.next
        }
    }
}

#if canImport(AppIntents)
@available(iOS 17.0, *)
private struct BootstrapAppIntentOverlayView: View {
    let onTapped: () -> Void

    var body: some View {
        Button(intent: OpenVoiceBootstrapIntent()) {
            Color.white.opacity(0.015)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture().onEnded {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    onTapped()
                }
            }
        )
    }
}

#endif
#endif
