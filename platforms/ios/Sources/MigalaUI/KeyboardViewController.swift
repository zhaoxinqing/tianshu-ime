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
    private var inKeyboardVoice: InKeyboardVoiceController!

    #if canImport(AppIntents)
    private var coldIntentMicHost: UIViewController?
    private var settingsIntentHost: UIViewController?
    private var bootstrapIntentHost: UIViewController?
    private var pendingColdSessionId: String = UUID().uuidString.lowercased()
    #endif

    private var darwinTokens: [(String, UUID)] = []

    open override func viewDidLoad() {
        super.viewDidLoad()
        provisionStaticAssetsIfNeeded()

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
        let handleVoiceSegment: (String, Bool) -> Void = { [weak self] text, autoPunctuate in
            self?.coordinator?.commitDictation(text, autoPunctuate: autoPunctuate)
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
                self.syncIntentOverlays(state: state)
            },
            onVoiceTrigger: { [weak self] in
                self?.routeVoiceAction(.voice)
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

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        canvasView.layoutIfNeeded()
        syncIntentOverlays(state: coordinator?.state ?? KeyboardUiState())
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        coordinator.applySettings(preferences.settings())
        coordinator.start(
            editor: proxyAdapter,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        if !shouldUseBackgroundDaemonVoice {
            inKeyboardVoice.prepareIdleIfAuthorized()
        }
    }

    open override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        inKeyboardVoice.parkOnDisappear()
        voiceClient.cancelActiveSession()
        coordinator.finish()
        rerankerSession.trimMemory()
    }

    open override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        inKeyboardVoice.evictOnMemoryWarning()
        rerankerSession.trimMemory()
    }

    private var shouldUseBackgroundDaemonVoice: Bool {
        let pref = preferences.settings().voiceEnginePreference
        if pref == .appleOnDeviceOnly {
            return false
        }
        if pref == .sherpaOnly {
            return true
        }
        // `.autoPreferSenseVoice`: only use background HostApp daemon if user explicitly activated it
        return voiceClient.isDaemonWarm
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
        } else if shouldUseBackgroundDaemonVoice {
            voiceClient.handle(action)
        } else {
            inKeyboardVoice.handle(action)
        }
    }

    open override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        coordinator?.textDidChangeExternally()
    }

    private func handleKeyboardAction(_ action: KeyboardAction) {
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
        case .togglePinyin:
            cancelAllVoiceSessions()
            let next = preferences.settings().chineseMode.next()
            preferences.setChineseMode(next)
            coordinator.applySettings(preferences.settings())
        case .setMode(let mode):
            cancelAllVoiceSessions()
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
            routeVoiceAction(action)
        default:
            if isAnyVoiceSessionActive {
                cancelAllVoiceSessions()
            }
            coordinator.accept(action)
        }
    }

    /// Synchronizes official `AppIntents` button overlays for:
    /// 1) iOS 18+ cold zero-jump `StartVoiceDictationIntent` (`openAppWhenRun = false`) once initial Mic auth is ready
    /// 2) `OpenVoiceBootstrapIntent` (`openAppWhenRun = true`) on `一键激活` (works 100% on iOS 16–18 where `openURL:` is blocked)
    /// 3) `OpenHostSettingsIntent` (`openAppWhenRun = true`) on toolbar `⚙` Settings icon
    private func syncIntentOverlays(state: KeyboardUiState) {
        #if canImport(AppIntents)
        // 1. Cold zero-jump mic overlay ONLY when user explicitly forced `.sherpaOnly` external model mode;
        //    default in-keyboard offline voice captures directly inside the keyboard with zero Dynamic Island dot!
        if #available(iOS 18.0, *),
           preferences.settings().voiceEnginePreference == .sherpaOnly,
           hasFullAccess,
           container.isSharedContainer,
           container.isVoiceBootstrapReady,
           !state.privateInput,
           state.voiceStatus.isEmpty,
           !voiceClient.isDaemonWarm,
           let micRect = canvasView.toolbarMicFrame,
           micRect.width > 10 {
            let sid = pendingColdSessionId
            let overlay = ColdZeroJumpMicOverlayView(sessionId: sid) { [weak self] launchedSid in
                guard let self else { return }
                self.coordinator.accept(.clear)
                self.voiceClient.attachIntentSession(sessionId: launchedSid, mode: .dictation)
                self.pendingColdSessionId = UUID().uuidString.lowercased()
            }
            mountOverlay(overlay, into: &coldIntentMicHost, frame: micRect)
        } else {
            coldIntentMicHost?.view.isHidden = true
        }

        // 2. `一键激活` bootstrap button overlay (`OpenVoiceBootstrapIntent`, iOS 17+; iOS 16 uses responder-chain `openURL:`)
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

        // 3. Toolbar `⚙` settings button overlay (`OpenHostSettingsIntent`, iOS 17+; iOS 16 uses responder-chain `openURL:`)
        if #available(iOS 17.0, *),
           state.voiceStatus.isEmpty,
           let settingsRect = canvasView.settingsButtonFrame,
           settingsRect.width > 10 {
            let overlay = SettingsAppIntentOverlayView { [weak self] in
                self?.cancelAllVoiceSessions()
            }
            mountOverlay(overlay, into: &settingsIntentHost, frame: settingsRect)
        } else {
            settingsIntentHost?.view.isHidden = true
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
@available(iOS 18.0, *)
private struct ColdZeroJumpMicOverlayView: View {
    let sessionId: String
    let onTriggered: (String) -> Void

    var body: some View {
        Button(intent: StartVoiceDictationIntent(sessionId: sessionId)) {
            Color.white.opacity(0.015)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture().onEnded {
                let launchedSid = sessionId
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
                    onTriggered(launchedSid)
                }
            }
        )
    }
}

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

@available(iOS 17.0, *)
private struct SettingsAppIntentOverlayView: View {
    let onTapped: () -> Void

    var body: some View {
        Button(intent: OpenHostSettingsIntent()) {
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
