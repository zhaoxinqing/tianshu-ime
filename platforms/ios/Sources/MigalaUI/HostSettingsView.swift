import Foundation
import MigalaCoreKit
import MigalaJumpFreeVoice

#if canImport(SwiftUI) && os(iOS)
import AVFoundation
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

public struct ExportDocumentFile: FileDocument {
    public static var readableContentTypes: [UTType] { [.data, .json, .plainText] }
    public let data: Data

    public init(data: Data) {
        self.data = data
    }

    public init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
public final class HostSettingsViewModel: ObservableObject {
    public enum ImportKind: Identifiable {
        case voiceModelZip
        case rerankerModelZip
        case customSchemeJson
        case userDictTsv

        public var id: String {
            switch self {
            case .voiceModelZip: return "voice_zip"
            case .rerankerModelZip: return "reranker_zip"
            case .customSchemeJson: return "scheme_json"
            case .userDictTsv: return "dict_tsv"
            }
        }

        public var progressTitle: String {
            switch self {
            case .voiceModelZip: return "正在解压并自检离线语音模型…"
            case .rerankerModelZip: return "正在导入并自检文字重排模型…"
            case .customSchemeJson: return "正在校验自定义双拼键位…"
            case .userDictTsv: return "正在校验并合并个人词库…"
            }
        }

        public var allowedTypes: [UTType] {
            switch self {
            case .voiceModelZip, .rerankerModelZip:
                return [.zip, .archive, .data, .item]
            case .customSchemeJson:
                return [.json, .plainText, .data, .item]
            case .userDictTsv:
                return [.tabSeparatedText, .plainText, .data, .item]
            }
        }
    }

    @Published public var settings: KeyboardSettings
    @Published public var isKeyboardEnabled: Bool = false
    @Published public var isMicAuthorized: Bool = false
    @Published public var isSpeechAuthorized: Bool = false
    @Published public var isOnDevicePackReady: Bool = false
    @Published public var isPermissionDenied: Bool = false
    @Published public var daemonState: VoiceDaemonState = VoiceDaemonState()
    @Published public var installedVoiceModels: [VoiceModelStore.Model] = []
    @Published public var activeVoiceModelId: String?
    @Published public var activeReranker: TextRerankerModelStore.Model?
    @Published public var rerankerDiagnosticText: String?
    @Published public var currentSchemeName: String = "天枢双拼（默认）"
    @Published public var bannerMessage: String?
    @Published public var voiceImportStatus: String?
    @Published public var rerankerImportStatus: String?
    @Published public var alertTitle: String = ""
    @Published public var alertMessage: String?
    @Published public var isBusy: Bool = false
    @Published public var busyLabel: String = "正在处理…"

    // Keep `isShowingImporter` separate from `pendingImportKind` so SwiftUI dismissing the sheet
    // BEFORE invoking the completion handler never wipes out the target import kind!
    @Published public var isShowingImporter: Bool = false
    @Published public var activeAllowedTypes: [UTType] = [.item]
    public private(set) var pendingImportKind: ImportKind?

    @Published public var exportDocument: ExportDocumentFile?
    @Published public var exportFilename: String = "export.dat"
    @Published public var isExporting: Bool = false

    public let container: AppGroupContainer
    public let preferences: ImePreferences
    public let assetStore: LocalAssetStore
    public let voiceStore: VoiceModelStore
    public let rerankerStore: TextRerankerModelStore
    public let ipc: VoiceIpcBus

    private var stateToken: UUID?
    private var bootstrapObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    public init() {
        let c = AppGroupContainer()
        let p = ImePreferences()
        self.container = c
        self.preferences = p
        self.settings = p.settings()
        self.assetStore = LocalAssetStore(container: c) {
            if let url = Bundle.main.url(forResource: "migala3", withExtension: "json"),
               let str = try? String(contentsOf: url, encoding: .utf8) {
                return str
            }
            return #"{"schemeId":"migala3","displayName":"天枢双拼","version":1,"zeroInitialKey":"2","initials":{"2":["b","c"],"3":["d","f","ch"],"4":["g","h","r"],"5":["j","k","l"],"6":["m","n"],"7":["p","q","s"],"8":["t","zh","sh"],"9":["w","x","y","z"]},"finals":{"1":["ong","ou","ing"],"2":["a","iang","ai"],"3":["e","ve","ue","er","en"],"4":["i","ia","uang","ie"],"5":["ang","an"],"6":["o","in","uo","iong","ui"],"7":["ao","uan"],"8":["un","iu","eng","u","v","ei"],"9":["ian","ua","uai","iao"]}}"#
        }
        self.voiceStore = VoiceModelStore(root: c.voiceModelsRoot)
        self.rerankerStore = TextRerankerModelStore(root: c.textRerankerModelsRoot)
        self.ipc = VoiceIpcBus(container: c)

        let bundledDict = Bundle.main.url(forResource: "sys_dict", withExtension: "bin")
        let bundledScheme = Bundle.main.url(forResource: "migala3", withExtension: "json")
        _ = try? c.ensureStaticAssetsInstalled(bundledDictURL: bundledDict, bundledSchemeURL: bundledScheme)

        ensureDaemonInitialized()
        voiceStore.recover()
        refreshAll()
        // NOTE: Do NOT auto-start background microphone standby on launch!
        // v1.2.5 defaults to in-keyboard on-demand offline voice so Dynamic Island NEVER shows a persistent yellow dot.

        self.stateToken = DarwinNotifier.shared.observe(DarwinNotifier.voiceStateChanged) { [weak self] in
            Task { @MainActor in
                self?.daemonState = self?.ipc.readState() ?? VoiceDaemonState()
            }
        }
        self.bootstrapObserver = NotificationCenter.default.addObserver(
            forName: .migalaVoiceBootstrapRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.settings.voiceEnginePreference == .sherpaOnly {
                    self.requestVoicePermissionsAndStartStandby()
                } else {
                    self.authorizeInKeyboardOfflineVoice()
                }
            }
        }
        self.activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAll()
            }
        }
    }

    deinit {
        if let t = stateToken {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceStateChanged, token: t)
        }
        if let obs = bootstrapObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let act = activeObserver {
            NotificationCenter.default.removeObserver(act)
        }
    }

    public func beginImport(_ kind: ImportKind) {
        guard !isBusy else { return }
        pendingImportKind = kind
        activeAllowedTypes = kind.allowedTypes
        isShowingImporter = true
    }

    public func ensureDaemonInitialized() {
        guard JumpFreeVoiceDaemon.shared == nil else { return }
        #if canImport(ActivityKit)
        let liveMgr: VoiceLiveActivityManaging?
        if #available(iOS 16.2, *) {
            liveMgr = SystemVoiceLiveActivityManager.shared
        } else {
            liveMgr = nil
        }
        #else
        let liveMgr: VoiceLiveActivityManaging? = nil
        #endif
        JumpFreeVoiceDaemon.shared = JumpFreeVoiceDaemon(
            container: container,
            preferences: preferences,
            voiceStore: voiceStore,
            ipc: ipc,
            liveActivity: liveMgr
        )
    }

    public func refreshAll() {
        settings = preferences.settings()
        daemonState = ipc.readState()
        installedVoiceModels = voiceStore.available()
        activeVoiceModelId = voiceStore.active()?.id
        activeReranker = rerankerStore.active()
        if let scheme = try? assetStore.currentScheme() {
            currentSchemeName = scheme.usingFallback ? "\(scheme.name) · 自定义文件已损坏回退" : scheme.name
        }
        let micPerm = AVAudioSession.sharedInstance().recordPermission
        let speechPerm = SFSpeechRecognizer.authorizationStatus()
        isMicAuthorized = (micPerm == .granted)
        isSpeechAuthorized = (speechPerm == .authorized)
        isPermissionDenied = (micPerm == .denied || speechPerm == .denied || speechPerm == .restricted)
        isOnDevicePackReady = AppleOnDeviceSpeechEngine.isSupportedOnDevice
        if isMicAuthorized && isSpeechAuthorized {
            container.markVoicePermissionsAuthorized()
        }
        let bundlePrefix = Bundle.main.bundleIdentifier ?? "org.zacard.migalaime"
        isKeyboardEnabled = UITextInputMode.activeInputModes.contains { mode in
            guard let id = mode.value(forKey: "identifier") as? String else { return false }
            return id.contains(bundlePrefix)
        }
    }

    public func saveSettings() {
        preferences.save(settings)
    }

    public func toggleVoiceStandby() {
        if ipc.isDaemonWarm() {
            JumpFreeVoiceDaemon.shared?.stopAll()
            bannerMessage = "已关闭后台免跳转语音守护并释放麦克风"
            refreshAll()
            return
        }
        requestVoicePermissionsAndStartStandby()
    }

    public func autoWarmStandbyIfAlreadyAuthorized() {
        guard settings.voiceStandbyPolicy != .onDemandOnly,
              !ipc.isDaemonWarm(),
              AVAudioSession.sharedInstance().recordPermission == .granted else {
            return
        }
        ensureDaemonInitialized()
        JumpFreeVoiceDaemon.shared?.activateStandby { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if case .success = result {
                    self.bannerMessage = "后台免跳转语音已自动进入热待命，切回任意应用即可直接语音输入"
                }
                self.refreshAll()
            }
        }
    }

    public func requestVoicePermissionsAndStartStandby() {
        ensureDaemonInitialized()
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
            guard let self else { return }
            guard micGranted else {
                Task { @MainActor in
                    self.presentAlert(title: "需要麦克风权限", message: "请在「系统设置 → 隐私与安全性 → 麦克风」中开启 Tianshu IME 的麦克风权限后再试。")
                }
                return
            }
            if self.settings.voiceEnginePreference != .sherpaOnly && self.voiceStore.active() == nil {
                SFSpeechRecognizer.requestAuthorization { authStatus in
                    if authStatus == .denied || authStatus == .restricted {
                        Task { @MainActor in
                            self.presentAlert(
                                title: "需要本地语音识别权限",
                                message: "未导入 SenseVoice 离线模型时需调用 iOS 端侧离线语音。请在「系统设置 → 隐私与安全性 → 语音识别」开启权限，或在下方导入 SenseVoice 模型 ZIP。"
                            )
                        }
                        return
                    }
                    self.startDaemonStandbyNow()
                }
            } else {
                self.startDaemonStandbyNow()
            }
        }
    }

    private func startDaemonStandbyNow() {
        // Pre-verify selected offline ASR engine so any missing SenseVoice / system dictation pack is caught immediately
        let resolved = OfflineAsrResolver.makeEngine(preference: settings.voiceEnginePreference, voiceStore: voiceStore)
        do {
            try resolved.engine.load(modelDirectory: resolved.modelDirectory)
            resolved.engine.close()
        } catch {
            Task { @MainActor in
                self.presentAlert(title: "离线语音引擎未就绪", message: error.localizedDescription)
                self.refreshAll()
            }
            return
        }

        JumpFreeVoiceDaemon.shared?.activateStandby { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.bannerMessage = "✅ 免跳转语音守护已就绪（引擎：\(resolved.engine.engineDisplayName)）！切回任意聊天应用，点麦克风或长按空格即可直接说话上屏"
                case .failure(let err):
                    self.presentAlert(title: "启动免跳转守护失败", message: err.localizedDescription)
                }
                self.refreshAll()
            }
        }
    }

    /// One-tap permission grant for the default Hex-style In-Keyboard On-Demand Offline Voice:
    /// Requests Microphone + Local Speech Recognition permissions and records authorization in App Group
    /// WITHOUT opening any background audio session (so Dynamic Island NEVER shows a yellow dot while idle!).
    public func authorizeInKeyboardOfflineVoice() {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
            guard let self else { return }
            guard micGranted else {
                Task { @MainActor in
                    self.refreshAll()
                    self.presentAlert(
                        title: "需要开启麦克风权限",
                        message: "请前往「系统设置 → 隐私与安全性 → 麦克风」开启 Tianshu IME 权限。天枢仅在您按住说话的几秒内按需启用麦克风，平时绝不占用。"
                    )
                }
                return
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshAll()
                    guard authStatus == .authorized else {
                        self.presentAlert(
                            title: "需要本地语音识别权限",
                            message: "请前往「系统设置 → 隐私与安全性 → 语音识别」开启 Tianshu IME 权限。识别全程强制锁定 iPhone 本地端侧离线模型（requiresOnDeviceRecognition = true），零联网无数据上传。"
                        )
                        return
                    }
                    self.container.markVoicePermissionsAuthorized()
                    if self.isOnDevicePackReady {
                        self.bannerMessage = "✅ 键盘内按需离线语音已就绪！平时零麦克风占用（不亮小黄点），切到任意聊天框点 🎤 或长按空格即可说话"
                    } else {
                        self.presentAlert(
                            title: "权限已就绪 · 差一步激活系统中文离线包",
                            message: "麦克风与本地语音权限均已开启！当前 iPhone 尚未缓存苹果内置离线中文语音包：请切换到 iOS 系统自带键盘点一次听写说句话，系统即会自动下载官方离线中文包，此后天枢键盘即可永久离线识别（含飞行模式）。"
                        )
                    }
                }
            }
        }
    }

    public func handleIncomingURL(_ url: URL) {
        guard url.scheme == "migalaime" else { return }
        if url.host == "voice-permissions" {
            authorizeInKeyboardOfflineVoice()
        } else if url.host == "voice-daemon" {
            if settings.voiceEnginePreference == .sherpaOnly {
                requestVoicePermissionsAndStartStandby()
            } else {
                authorizeInKeyboardOfflineVoice()
            }
        } else {
            refreshAll()
        }
    }

    public func handleFileImporterCompletion(_ result: Result<[URL], Error>) {
        guard let kind = pendingImportKind else { return }
        pendingImportKind = nil

        switch result {
        case .failure(let error):
            presentAlert(title: "读取所选文件失败", message: error.localizedDescription)
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            runImport(kind: kind, pickedURL: pickedURL)
        }
    }

    private func runImport(kind: ImportKind, pickedURL: URL) {
        isBusy = true
        busyLabel = kind.progressTitle
        bannerMessage = nil

        // Immediately acquire security-scoped access on the main thread and stage a local copy
        // so iOS DocumentPicker never revokes file permissions while background unpacking runs!
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        let tempCopyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("migala-pick-\(UUID().uuidString)-\(pickedURL.lastPathComponent)")

        let vStore = self.voiceStore
        let rStore = self.rerankerStore
        let aStore = self.assetStore

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                if scoped { pickedURL.stopAccessingSecurityScopedResource() }
                try? FileManager.default.removeItem(at: tempCopyURL)
            }

            var succeeded = false
            let title: String
            let detail: String

            do {
                var coordError: NSError?
                var copyErr: Error?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: pickedURL, options: .withoutChanges, error: &coordError) { coordinatedURL in
                    do {
                        if FileManager.default.fileExists(atPath: tempCopyURL.path) {
                            try FileManager.default.removeItem(at: tempCopyURL)
                        }
                        try FileManager.default.copyItem(at: coordinatedURL, to: tempCopyURL)
                    } catch {
                        copyErr = error
                    }
                }
                if let coordError { throw coordError }
                if let copyErr { throw copyErr }

                switch kind {
                case .voiceModelZip:
                    let model = try vStore.importArchive(at: tempCopyURL) { stagingDir in
                        if SherpaOnnxCRuntime.isAvailable {
                            let engine = SherpaOnnxAsrEngine()
                            try engine.load(modelDirectory: stagingDir)
                            try engine.selfTest()
                            engine.close()
                        }
                    }
                    let mb = String(format: "%.1f", Double(model.sizeBytes) / 1_048_576.0)
                    let onnxStatus = SherpaOnnxCRuntime.isAvailable ? "已通过 1 秒静音 ONNX 推理自检" : "模型文件已校验落盘"
                    succeeded = true
                    title = "语音模型导入成功"
                    detail = "已激活 \(model.family) 离线语音模型（\(mb) MB，\(onnxStatus)）。"

                case .rerankerModelZip:
                    let model = try rStore.importArchive(at: tempCopyURL)
                    let mb = String(format: "%.1f", Double(model.sizeBytes) / 1_048_576.0)
                    succeeded = true
                    title = "文字重排模型导入成功"
                    detail = "已激活「\(model.name)」（\(mb) MB，架构 \(model.architecture)），已通过语义自检！"

                case .customSchemeJson:
                    let scheme = try aStore.installScheme(from: tempCopyURL)
                    succeeded = true
                    title = "自定义键位已生效"
                    detail = "已成功导入并启用键位方案：\(scheme.name)"

                case .userDictTsv:
                    try aStore.restoreUserDictionary(from: tempCopyURL)
                    succeeded = true
                    title = "词库恢复成功"
                    detail = "跨端个人词库已通过校验并无损合并至本机词库。"
                }
            } catch {
                title = "导入失败"
                detail = error.localizedDescription
            }

            Task { @MainActor in
                guard let self else { return }
                self.isBusy = false
                if kind == .voiceModelZip {
                    self.voiceImportStatus = (succeeded ? "✅ " : "❌ ") + detail
                    if succeeded && self.settings.voiceEnginePreference == .appleOnDeviceOnly {
                        self.settings.voiceEnginePreference = .autoPreferSenseVoice
                        self.saveSettings()
                    }
                } else if kind == .rerankerModelZip {
                    self.rerankerImportStatus = (succeeded ? "✅ " : "❌ ") + detail
                    if succeeded && !self.settings.neuralRerankEnabled {
                        self.settings.neuralRerankEnabled = true
                        self.saveSettings()
                    }
                }
                self.bannerMessage = detail
                self.refreshAll()
                // Wait briefly for UIDocumentPicker sheet dismissal animation to complete so UIKit never drops the alert
                try? await Task.sleep(nanoseconds: 350_000_000)
                self.presentAlert(title: title, message: detail)
            }
        }
    }

    public func runRerankerDiagnostic() {
        guard let model = activeReranker else { return }
        isBusy = true
        busyLabel = "正在运行端侧 AI 语义消歧自检…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let diag = NeuralRerankerSession.runDiagnostic(model: model)
            Task { @MainActor in
                guard let self else { return }
                self.isBusy = false
                if let diag {
                    let status = diag.passed ? "通过 ✅" : "异常 ⚠️"
                    let text = String(
                        format: "语义自检%@ · 耗时 %.2f ms\n• 今天去医院 → %@ (分差 Δ%.2f)\n• 参加下午的 → %@ (分差 Δ%.2f)",
                        status, diag.latencyMs, diag.hospitalWinner, diag.hospitalMargin, diag.meetingWinner, diag.meetingMargin
                    )
                    self.rerankerDiagnosticText = text
                    self.presentAlert(title: "AI 语义重排自检结果", message: text)
                } else {
                    self.rerankerDiagnosticText = "模型诊断执行失败"
                    self.presentAlert(title: "诊断失败", message: "无法打开或执行文字重排模型。")
                }
            }
        }
    }

    public func prepareSchemeExport() {
        guard let scheme = try? assetStore.currentScheme(),
              let data = scheme.json.data(using: .utf8) else {
            presentAlert(title: "导出失败", message: "无法读取当前键位配置")
            return
        }
        exportDocument = ExportDocumentFile(data: data)
        exportFilename = "migala3.json"
        isExporting = true
    }

    public func prepareUserDictExport() {
        do {
            let bytes = try assetStore.backupUserDictionary()
            exportDocument = ExportDocumentFile(data: bytes)
            exportFilename = "backup.migala-userdict.tsv"
            isExporting = true
        } catch {
            presentAlert(title: "词库备份失败", message: error.localizedDescription)
        }
    }

    private func presentAlert(title: String, message: String) {
        self.alertTitle = title
        self.alertMessage = message
    }
}

public struct MigalaHostRootView: View {
    @Environment(\.openURL) private var openURL
    @StateObject private var vm = HostSettingsViewModel()
    @State private var sandboxNormal = ""
    @State private var sandboxNumber = ""
    @State private var sandboxPassword = ""
    @State private var showFuzzySheet = false
    @State private var showPhrasesSheet = false

    public init() {}

    public var body: some View {
        ZStack {
            NavigationStack {
                List {
                    headerSection
                    setupWizardSection
                    jumpFreeVoiceSection
                    sandboxSection
                    neuralRerankerSection
                    keyboardPreferencesSection
                    crossPlatformAssetsSection
                }
                .navigationTitle("天枢输入法")
                .onAppear {
                    vm.refreshAll()
                }
                .onOpenURL { url in vm.handleIncomingURL(url) }
                .fileImporter(
                    isPresented: $vm.isShowingImporter,
                    allowedContentTypes: vm.activeAllowedTypes,
                    allowsMultipleSelection: false
                ) { result in
                    vm.handleFileImporterCompletion(result)
                }
                .fileExporter(
                    isPresented: $vm.isExporting,
                    document: vm.exportDocument,
                    contentType: .data,
                    defaultFilename: vm.exportFilename
                ) { res in
                    if case .success = res {
                        vm.alertTitle = "导出成功"
                        vm.alertMessage = "文件已保存至 iOS「文件」App。"
                    }
                }
                .alert(
                    vm.alertTitle,
                    isPresented: Binding(
                        get: { vm.alertMessage != nil },
                        set: { if !$0 { vm.alertMessage = nil } }
                    )
                ) {
                    Button("好的", role: .cancel) { vm.alertMessage = nil }
                } message: {
                    Text(vm.alertMessage ?? "")
                }
                .sheet(isPresented: $showFuzzySheet) {
                    FuzzyPinyinSettingsSheet(flags: $vm.settings.fuzzyFlags) {
                        vm.saveSettings()
                    }
                }
                .sheet(isPresented: $showPhrasesSheet) {
                    QuickPhrasesSettingsSheet(phrases: $vm.settings.quickPhrases) {
                        vm.saveSettings()
                    }
                }
            }

            if vm.isBusy {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(vm.busyLabel)
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 22)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .environment(\.colorScheme, .dark)
            }
        }
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("v1.2.5 · 零联网")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.14))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                    Text("按需直录 · 零常亮黄点")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.15))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                    Text(vm.container.isSharedContainer ? "App Group 已连通" : "签名缺 App Group")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((vm.container.isSharedContainer ? Color.teal : Color.orange).opacity(0.16))
                        .foregroundStyle(vm.container.isSharedContainer ? .teal : .orange)
                        .clipShape(Capsule())
                }
                Text("纯本地九宫格天枢双拼 / 26键全拼 / 离线英文词联想 / Qwen3-0.6B 蒸馏语义重排 / 键盘内按需离线语音。开启「允许完全访问」仅用于本机词库、模型容器与键盘内离线语音权限，100% 零网络请求、零数据上传。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let banner = vm.bannerMessage, !banner.isEmpty {
                    Text(banner)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var setupWizardSection: some View {
        Section("1. 快速启用向导") {
            HStack {
                Image(systemName: vm.isKeyboardEnabled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(vm.isKeyboardEnabled ? .green : .orange)
                Text(vm.isKeyboardEnabled ? "已在系统键盘列表中启用天枢输入法" : "请前往「系统设置 → 通用 → 键盘 → 键盘」添加 Tianshu Keyboard 并开启「允许完全访问」")
                    .font(.subheadline)
            }
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Label("打开 iOS 系统设置启用键盘", systemImage: "gearshape.fill")
            }
        }
    }

    private var jumpFreeVoiceSection: some View {
        Section("2. 键盘内按需离线语音（告别常亮小黄点 · 零联网说明）") {
            let allReady = vm.isMicAuthorized && vm.isSpeechAuthorized && vm.isOnDevicePackReady

            VStack(alignment: .leading, spacing: 8) {
                Label("为什么不再常亮灵动岛小黄点？", systemImage: "shield.lefthalf.filled.badge.checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Text("""
                • 按需启用、松手即灭：采用键盘内按需音频采集架构，平时打字、切应用或锁屏绝不占用麦克风，灵动岛绝不常亮黄点；仅在您点击键盘「🎤」或长按「空格键」说话的几秒钟内开启麦克风，说完立即释放。
                • iPhone 内置模型、100% 离线零传输：默认直接调用 iOS 系统内置的 Apple Neural Engine 端侧离线语音模型（强制锁定 requiresOnDeviceRecognition = true，内嵌音频桥已通过规则表封死全部网络访问），不联网、不上传任何音频或文字，飞行模式下同样可用。
                • 首次启用说明：① 开启键盘「允许完全访问」；② 点击下方按钮完成麦克风与本地语音授权；③ 若新设备提示未就绪中文语音包，只需切到 iOS 系统自带键盘点一次听写，苹果系统即会自动下载官方离线中文包，此后永久离线可用。
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 6) {
                voiceCheckRow(
                    ok: vm.isMicAuthorized,
                    title: "麦克风权限",
                    detail: vm.isMicAuthorized ? "已授权（仅说话时按需开启）" : "待授权"
                )
                voiceCheckRow(
                    ok: vm.isSpeechAuthorized,
                    title: "本地语音识别权限",
                    detail: vm.isSpeechAuthorized ? "已授权（强制端侧离线）" : "待授权"
                )
                voiceCheckRow(
                    ok: vm.isOnDevicePackReady,
                    title: "iOS 系统内置离线中文包",
                    detail: vm.isOnDevicePackReady ? "已就绪（支持飞行模式离线转写）" : "需在系统自带键盘听写一次触发苹果下载"
                )
            }
            .padding(.vertical, 2)

            if allReady {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text("键盘内按需离线语音已全部就绪！无需开启任何后台守护，在任意聊天框点击「🎤」或长按「空格键」即可直接说话上屏。")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
                .padding(.vertical, 2)
            } else if vm.isPermissionDenied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    Label("前往系统设置开启麦克风与语音识别权限", systemImage: "gear.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                }
            } else {
                Button {
                    vm.authorizeInKeyboardOfflineVoice()
                } label: {
                    Label("一键授权麦克风与本地离线语音（不开启后台常驻）", systemImage: "mic.badge.plus")
                        .font(.subheadline.weight(.semibold))
                }
            }

            DisclosureGroup("进阶可选项：外部 SenseVoice 离线模型与后台待命") {
                Text("说明：日常使用推荐保持上方默认的「iOS 系统内置离线语音（键盘内按需直录）」，无需导入模型且绝不常亮黄点。仅当您导入了外部 200MB SenseVoice 模型并希望在键盘中使用它时，才需手动开启后台待命（后台待命期间系统会显示麦克风黄点）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)

                Picker("离线语音引擎", selection: $vm.settings.voiceEnginePreference) {
                    ForEach(VoiceEnginePreference.allCases, id: \.self) { pref in
                        Text(pref.displayName).tag(pref)
                    }
                }
                .onChange(of: vm.settings.voiceEnginePreference) { _ in vm.saveSettings() }

                let warm = vm.ipc.isDaemonWarm()
                Button {
                    vm.toggleVoiceStandby()
                } label: {
                    Label(
                        warm ? "关闭后台语音守护并立即熄灭麦克风黄点" : "手动开启后台语音热待命（仅外部 SenseVoice 使用）",
                        systemImage: warm ? "stop.circle.fill" : "waveform.circle"
                    )
                    .foregroundStyle(warm ? .red : .blue)
                }

                Picker("后台保活策略", selection: $vm.settings.voiceStandbyPolicy) {
                    ForEach(VoiceStandbyPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .onChange(of: vm.settings.voiceStandbyPolicy) { _ in vm.saveSettings() }

                ForEach(vm.installedVoiceModels, id: \.id) { model in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("✅ 已安装：\(model.family) 离线模型 (\(String(format: "%.1f", Double(model.sizeBytes) / 1_048_576.0)) MB)")
                                .font(.subheadline.weight(.semibold))
                            Text("ID: \(model.id.prefix(8))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if vm.activeVoiceModelId == model.id {
                            Text("已启用")
                                .font(.caption.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.15))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        } else {
                            Button("启用") {
                                try? vm.voiceStore.activate(id: model.id)
                                vm.refreshAll()
                            }
                            .buttonStyle(.bordered)
                        }
                        Button(role: .destructive) {
                            try? vm.voiceStore.remove(id: model.id)
                            vm.voiceImportStatus = nil
                            vm.refreshAll()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if let vStatus = vm.voiceImportStatus {
                    Text(vStatus)
                        .font(.caption)
                        .foregroundStyle(vStatus.hasPrefix("✅") ? .green : .red)
                }

                Button {
                    vm.beginImport(.voiceModelZip)
                } label: {
                    Label("从「文件」导入 SenseVoice / Whisper 离线模型 ZIP", systemImage: "square.and.arrow.down")
                }
                .disabled(vm.isBusy)
            }
        }
    }

    private func voiceCheckRow(ok: Bool, title: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "clock.badge.exclamationmark")
                .foregroundStyle(ok ? .green : .orange)
                .font(.subheadline)
            Text(title)
                .font(.caption.weight(.semibold))
            Spacer()
            Text(detail)
                .font(.caption2)
                .foregroundStyle(ok ? Color.secondary : Color.orange)
        }
    }

    private var sandboxSection: some View {
        Section("3. 输入测试沙盒") {
            TextField("普通文本（实测九宫格天枢双拼、AI 重排与免跳转语音）", text: $sandboxNormal)
                .submitLabel(.search)
            TextField("纯数字输入测试", text: $sandboxNumber)
                .keyboardType(.decimalPad)
            SecureField("密码安全框（自动禁用中文、AI、语音与词库学习）", text: $sandboxPassword)
        }
    }

    private var neuralRerankerSection: some View {
        Section("4. 本地文字重排模型（Qwen3-0.6B 蒸馏离线 AI）") {
            Toggle("启用端侧神经语义重排与 AI 联想词", isOn: $vm.settings.neuralRerankEnabled)
                .onChange(of: vm.settings.neuralRerankEnabled) { _ in vm.saveSettings() }

            if let model = vm.activeReranker {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("✅ 已激活：\(model.name)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.green)
                        Spacer()
                        Text("\(String(format: "%.1f", Double(model.sizeBytes) / 1_048_576.0)) MB")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                    Text("架构：\(model.architecture) · 10ms 防闪烁同步窗口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("运行语义消歧诊断自检（医院挂号 / 下午会议）") {
                    vm.runRerankerDiagnostic()
                }
                .disabled(vm.isBusy)

                if let diag = vm.rerankerDiagnosticText {
                    Text(diag)
                        .font(.caption)
                        .foregroundStyle(.purple)
                }
                Button("移除文字重排模型释放空间", role: .destructive) {
                    vm.rerankerStore.removeActive()
                    vm.rerankerDiagnosticText = nil
                    vm.rerankerImportStatus = nil
                    vm.refreshAll()
                }
            } else {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("尚未导入文字重排模型（当前使用内置二元语法与词频引擎）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let rStatus = vm.rerankerImportStatus {
                Text(rStatus)
                    .font(.caption)
                    .foregroundStyle(rStatus.hasPrefix("✅") ? .green : .red)
            }

            Button {
                vm.beginImport(.rerankerModelZip)
            } label: {
                Label("从「文件」导入 Qwen3 蒸馏 Q4_0 / INT8 文字重排模型 ZIP", systemImage: "cpu")
            }
            .disabled(vm.isBusy)
        }
    }

    private var keyboardPreferencesSection: some View {
        Section("5. 输入模式、主题与手感微调") {
            Picker("中文输入模式", selection: $vm.settings.chineseMode) {
                ForEach(MigalaInputMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .onChange(of: vm.settings.chineseMode) { _ in vm.saveSettings() }

            Picker("键盘视觉主题", selection: $vm.settings.themePreset) {
                ForEach(ImeThemePreset.allCases, id: \.self) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .onChange(of: vm.settings.themePreset) { _ in vm.saveSettings() }

            Picker("单手模式", selection: $vm.settings.oneHanded) {
                ForEach(OneHandedMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .onChange(of: vm.settings.oneHanded) { _ in vm.saveSettings() }

            Toggle("显示按键双拼声韵母与符号助记", isOn: $vm.settings.showKeyHints)
                .onChange(of: vm.settings.showKeyHints) { _ in vm.saveSettings() }

            Toggle("按键触感震动反馈", isOn: $vm.settings.haptics)
                .onChange(of: vm.settings.haptics) { _ in vm.saveSettings() }

            if vm.settings.haptics {
                Picker("震动强度", selection: $vm.settings.hapticStrength) {
                    Text("轻柔").tag(1)
                    Text("标准").tag(2)
                    Text("清脆").tag(3)
                }
                .pickerStyle(.segmented)
                .onChange(of: vm.settings.hapticStrength) { _ in vm.saveSettings() }
            }

            VStack(alignment: .leading) {
                Text("键盘高度比例：\(vm.settings.heightPercent)%")
                    .font(.subheadline)
                Slider(
                    value: Binding(
                        get: { Double(vm.settings.heightPercent) },
                        set: {
                            vm.settings.heightPercent = Int($0.rounded())
                            vm.saveSettings()
                        }
                    ),
                    in: 75...130,
                    step: 5
                )
            }

            Button("配置 11 组拼音模糊音（已启用 \(vm.settings.fuzzyFlags.nonzeroBitCount) 组）") {
                showFuzzySheet = true
            }
            Button("编辑常用短语（共 \(vm.settings.quickPhrases.count) 条）") {
                showPhrasesSheet = true
            }
        }
    }

    private var crossPlatformAssetsSection: some View {
        Section("6. 跨端词库备份与自定义键位（与 Android 100% 互通）") {
            Text("当前键位方案：\(vm.currentSchemeName)")
                .font(.subheadline)
            Button("导入自定义双拼键位 JSON") { vm.beginImport(.customSchemeJson) }
            Button("导出当前双拼键位 JSON") { vm.prepareSchemeExport() }
            Button("恢复内置默认米旮旯3键位") {
                try? vm.assetStore.resetToDefaultScheme()
                vm.alertTitle = "已恢复默认键位"
                vm.alertMessage = "已恢复为内置米旮旯3默认双拼方案。"
                vm.refreshAll()
            }
            Divider()
            Button("备份个人自学习词库 (.migala-userdict.tsv)") { vm.prepareUserDictExport() }
            Button("导入并合并跨端备份词库 (.migala-userdict.tsv)") { vm.beginImport(.userDictTsv) }
        }
    }
}

private struct FuzzyPinyinSettingsSheet: View {
    @Binding var flags: UInt32
    let onCommit: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(FuzzyFlags.options.enumerated()), id: \.offset) { _, item in
                    Toggle(
                        item.label,
                        isOn: Binding(
                            get: { (flags & item.flag) != 0 },
                            set: { on in
                                if on { flags |= item.flag } else { flags &= ~item.flag }
                                onCommit()
                            }
                        )
                    )
                }
            }
            .navigationTitle("模糊音配置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct QuickPhrasesSettingsSheet: View {
    @Binding var phrases: [String]
    let onCommit: () -> Void
    @State private var newPhrase = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("新增常用语") {
                    HStack {
                        TextField("输入常用回复短语…", text: $newPhrase)
                        Button("添加") {
                            let trimmed = newPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            phrases.insert(trimmed, at: 0)
                            newPhrase = ""
                            onCommit()
                        }
                    }
                }
                Section("已保存短语") {
                    ForEach(phrases, id: \.self) { item in
                        Text(item)
                    }
                    .onDelete { offsets in
                        phrases.remove(atOffsets: offsets)
                        onCommit()
                    }
                }
            }
            .navigationTitle("常用短语管理")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
#endif
