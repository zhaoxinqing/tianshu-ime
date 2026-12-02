import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

#if canImport(UIKit) && os(iOS)
#if canImport(AppIntents)
import AppIntents
#endif
import SwiftUI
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
/// Respects the 60–70 MB Jetsam ceiling (`< 30 MB` dirty RAM) and powers Jump-Free Speech Recognition (`不跳转语音识别`).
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
    private var voiceClient: KeyboardVoiceClient!

    #if canImport(AppIntents)
    private var coldIntentMicHost: UIViewController?
    private var pendingColdSessionId: String = UUID().uuidString.lowercased()
    #endif

    private var darwinTokens: [(String, UUID)] = []

    open override func viewDidLoad() {
        super.viewDidLoad()
        provisionStaticAssetsIfNeeded()

        proxyAdapter = TextDocumentProxyAdapter(controller: self)
        voiceClient = KeyboardVoiceClient(
            ipc: VoiceIpcBus(container: container),
            hasFullAccess: { [weak self] in self?.hasFullAccess ?? false },
            onUiUpdate: { [weak self] snap in
                self?.coordinator?.updateVoiceUi(
                    status: snap.status,
                    subtitle: snap.subtitle,
                    engineBadge: snap.engineBadge,
                    level: snap.level,
                    recording: snap.recording,
                    error: snap.isError,
                    needsBootstrap: snap.needsBootstrap
                )
            },
            onCommitSegment: { [weak self] text, autoPunctuate in
                self?.coordinator?.commitDictation(text, autoPunctuate: autoPunctuate)
            },
            onOpenBootstrapURL: { [weak self] url in
                self?.openContainingAppURL(url)
            }
        )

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
                self.syncColdZeroJumpIntentOverlay(state: state)
            },
            onVoiceTrigger: { [weak self] in
                self?.voiceClient.handle(.voice)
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
        voiceClient.cancelActiveSession()
        coordinator.finish()
        rerankerSession.trimMemory()
    }

    open override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Immediately drop Neural LM KV-cache + mmap handle to stay well below iOS 60 MB Jetsam limit!
        rerankerSession.trimMemory()
    }

    open override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        coordinator?.textDidChangeExternally()
    }

    private func handleKeyboardAction(_ action: KeyboardAction) {
        switch action {
        case .openSettings:
            voiceClient.cancelActiveSession()
            if let url = URL(string: "migalaime://settings") {
                openContainingAppURL(url)
            }
        case .dismissKeyboard:
            voiceClient.cancelActiveSession()
            dismissKeyboard()
        case .nextInputMode:
            advanceToNextInputMode()
        case .togglePinyin:
            voiceClient.cancelActiveSession()
            let next = preferences.settings().chineseMode.next()
            preferences.setChineseMode(next)
            coordinator.applySettings(preferences.settings())
        case .setMode(let mode):
            voiceClient.cancelActiveSession()
            preferences.setChineseMode(mode)
            coordinator.applySettings(preferences.settings())
        case .setOneHanded(let mode):
            preferences.setOneHanded(mode)
            coordinator.applySettings(preferences.settings())
        case .voice, .voiceDown, .voiceHold, .voiceRelease, .voiceCancel, .voiceBootstrap:
            guard coordinator.permitsVoice else { return }
            if action == .voice || action == .voiceHold {
                coordinator.accept(.clear)
            }
            voiceClient.handle(action)
        default:
            if voiceClient.isSessionActive {
                voiceClient.cancelActiveSession()
            }
            coordinator.accept(action)
        }
    }

    /// On iOS 18+, when `JumpFreeVoiceDaemon` is cold (`!voiceClient.isDaemonWarm`) and Full Access is enabled,
    /// places a zero-chrome SwiftUI `Button(intent: StartVoiceDictationIntent)` directly over the `🎤` toolbar slot.
    /// Tapping it wakes `HostApp` in the background (`openAppWhenRun = false` — ZERO foreground jump!), starts the
    /// Dynamic Island Live Activity + recording, and attaches `KeyboardVoiceClient` immediately!
    private func syncColdZeroJumpIntentOverlay(state: KeyboardUiState) {
        #if canImport(AppIntents)
        if #available(iOS 18.0, *),
           hasFullAccess,
           !state.privateInput,
           state.voiceStatus.isEmpty,
           !voiceClient.isDaemonWarm,
           let micRect = canvasView.toolbarMicFrame {
            let sid = pendingColdSessionId
            let overlay = ColdZeroJumpMicOverlayView(sessionId: sid) { [weak self] launchedSid in
                guard let self else { return }
                self.coordinator.accept(.clear)
                self.voiceClient.attachIntentSession(sessionId: launchedSid, mode: .dictation)
                self.pendingColdSessionId = UUID().uuidString.lowercased()
            }
            if let host = coldIntentMicHost as? UIHostingController<ColdZeroJumpMicOverlayView> {
                host.rootView = overlay
                host.view.frame = micRect
                host.view.isHidden = false
            } else {
                let host = UIHostingController(rootView: overlay)
                host.view.backgroundColor = .clear
                host.view.isOpaque = false
                host.view.frame = micRect
                addChild(host)
                canvasView.addSubview(host.view)
                host.didMove(toParent: self)
                coldIntentMicHost = host
            }
            return
        }
        coldIntentMicHost?.view.isHidden = true
        #endif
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

    private func openContainingAppURL(_ url: URL) {
        extensionContext?.open(url, completionHandler: nil)
        // Responder chain fallback for custom keyboard extensions on iOS
        let selector = sel_registerName("openURL:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector) {
                _ = current.perform(selector, with: url)
                break
            }
            responder = current.next
        }
    }
}

#if canImport(AppIntents)
@available(iOS 18.0, *)
private struct ColdZeroJumpMicOverlayView: View {
    let sessionId: String
    let onTriggered: (String) -> Void

    var body: some View {
        Button(intent: StartVoiceDictationIntent(sessionId: sessionId)) {
            Color.white.opacity(0.001)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture().onEnded {
                onTriggered(sessionId)
            }
        )
    }
}
#endif
#endif
