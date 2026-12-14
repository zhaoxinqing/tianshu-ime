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
        case rerankerModelZip
        case customSchemeJson
        case userDictTsv

        public var id: String {
            switch self {
            case .rerankerModelZip: return "reranker_zip"
            case .customSchemeJson: return "scheme_json"
            case .userDictTsv: return "dict_tsv"
            }
        }

        public var progressTitle: String {
            switch self {
            case .rerankerModelZip: return "正在导入并自检文字重排模型…"
            case .customSchemeJson: return "正在校验自定义双拼键位…"
            case .userDictTsv: return "正在校验并合并个人词库…"
            }
        }

        public var allowedTypes: [UTType] {
            switch self {
            case .rerankerModelZip:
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
    @Published public var activeReranker: TextRerankerModelStore.Model?
    @Published public var rerankerDiagnosticText: String?
    @Published public var currentSchemeName: String = "天枢双拼（默认）"
    @Published public var bannerMessage: String?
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
    public let rerankerStore: TextRerankerModelStore

    private var bootstrapObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var settingsObserver: UUID?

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
        self.rerankerStore = TextRerankerModelStore(root: c.textRerankerModelsRoot)

        let bundledDict = Bundle.main.url(forResource: "sys_dict", withExtension: "bin")
        let bundledScheme = Bundle.main.url(forResource: "migala3", withExtension: "json")
        _ = try? c.ensureStaticAssetsInstalled(bundledDictURL: bundledDict, bundledSchemeURL: bundledScheme)

        refreshAll()
        // NOTE: Do NOT auto-start background microphone standby on launch!
        // v1.2.6 defaults to in-keyboard on-demand offline voice so Dynamic Island never shows a persistent yellow dot.

        self.bootstrapObserver = NotificationCenter.default.addObserver(
            forName: .migalaVoiceBootstrapRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.authorizeInKeyboardOfflineVoice()
            }
        }
        self.settingsObserver = DarwinNotifier.shared.observe(DarwinNotifier.prefsChanged) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let current = self.preferences.settings()
                if self.settings != current { self.settings = current }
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
        if let settingsObserver {
            DarwinNotifier.shared.removeObserver(name: DarwinNotifier.prefsChanged, token: settingsObserver)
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

    public func refreshAll() {
        settings = preferences.settings()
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
                        self.bannerMessage = "键盘离线语音已就绪。点麦克风或长按空格即可说话。"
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
            authorizeInKeyboardOfflineVoice()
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
                if kind == .rerankerModelZip {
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
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var vm = HostSettingsViewModel()
    @State private var sandboxNormal = ""
    @State private var sandboxNumber = ""
    @State private var sandboxPassword = ""
    @State private var showFuzzySheet = false
    @State private var showPhrasesSheet = false

    public init() {}

    private var highlightPicker: some View {
        List(FinalHighlight.allCases, id: \.self) { option in
            let hex = option.color(preset: vm.settings.themePreset, dark: colorScheme == .dark)
            let color = Color(uiColor: UIColor(hexString: hex))
            Button {
                vm.settings.finalHighlight = option
                vm.saveSettings()
            } label: {
                HStack {
                    Circle().fill(color).frame(width: 18, height: 18)
                    Text(option.label).foregroundColor(.primary)
                    Spacer()
                    Text("eng ang").fontWeight(.semibold).foregroundColor(color)
                    if vm.settings.finalHighlight == option {
                        Image(systemName: "checkmark").accessibilityLabel("已选中")
                    }
                }
            }
        }
        .navigationTitle("韵母高亮颜色")
    }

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
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "keyboard.fill")
                        .font(.system(size: 29, weight: .semibold))
                        .foregroundStyle(.blue)
                        .frame(width: 56, height: 56)
                        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("天枢输入法")
                            .font(.title2.bold())
                        Text("离线输入，专注表达")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        Text("v\(version)")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                }

                Text("九宫格和全键盘均支持全拼、双拼。在「输入与外观」中选择全键双拼方案，试试小鹤双拼 vsgo 输入「中国」。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack(spacing: 14) {
                    Label("离线运行", systemImage: "lock.shield.fill")
                    Label("按需麦克风", systemImage: "waveform")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.teal)

                if !vm.container.isSharedContainer {
                    Label("键盘服务未就绪，请重新安装后再试。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }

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
        Section("开始使用") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Text("1")
                        .font(.caption.bold())
                        .foregroundStyle(.blue)
                        .frame(width: 22, height: 22)
                        .background(Color.blue.opacity(0.12), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("添加键盘")
                            .font(.subheadline.weight(.semibold))
                        Text("设置 → 通用 → 键盘 → 键盘 → 添加新键盘")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    Text("2")
                        .font(.caption.bold())
                        .foregroundStyle(.blue)
                        .frame(width: 22, height: 22)
                        .background(Color.blue.opacity(0.12), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许完全访问")
                            .font(.subheadline.weight(.semibold))
                        Text("选择天枢输入法并开启“允许完全访问”，以共享词库、模型和设置。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Image(systemName: vm.isKeyboardEnabled ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(vm.isKeyboardEnabled ? .green : .secondary)
                    Text(vm.isKeyboardEnabled ? "键盘已经添加" : "完成系统设置后返回此页检查")
                        .font(.caption.weight(.semibold))
                }
            }

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Label("打开键盘设置", systemImage: "gearshape.fill")
            }
        }
    }

    private var jumpFreeVoiceSection: some View {
        Section("语音输入") {
            let allReady = vm.isMicAuthorized && vm.isSpeechAuthorized && vm.isOnDevicePackReady

            Text("在输入框里长按空格开始说话，松手后文字直接上屏。普通打字和两次听写之间不会占用麦克风。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                voiceCheckRow(
                    ok: vm.isMicAuthorized,
                    title: "麦克风权限",
                    detail: vm.isMicAuthorized ? "已授权" : "待授权"
                )
                voiceCheckRow(
                    ok: vm.isSpeechAuthorized,
                    title: "语音识别权限",
                    detail: vm.isSpeechAuthorized ? "已授权" : "待授权"
                )
                voiceCheckRow(
                    ok: vm.isOnDevicePackReady,
                    title: "系统离线语音包",
                    detail: vm.isOnDevicePackReady ? "已就绪" : "需在系统键盘听写一次完成下载"
                )
            }
            .padding(.vertical, 2)

            if allReady {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text("语音输入已就绪")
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
                    Label("去系统设置开启权限", systemImage: "gear.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                }
            } else {
                Button {
                    vm.authorizeInKeyboardOfflineVoice()
                } label: {
                    Label("授权语音输入", systemImage: "mic.badge.plus")
                        .font(.subheadline.weight(.semibold))
                }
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
        Section("试一试") {
            TextField("在这里输入文字", text: $sandboxNormal)
                .submitLabel(.search)
            TextField("数字输入", text: $sandboxNumber)
                .keyboardType(.decimalPad)
            SecureField("密码输入（自动关闭学习与语音）", text: $sandboxPassword)
        }
    }

    private var neuralRerankerSection: some View {
        Section("文字智能") {
            Toggle("启用端侧文字重排", isOn: $vm.settings.neuralRerankEnabled)
                .onChange(of: vm.settings.neuralRerankEnabled) { _ in vm.saveSettings() }
            Text("根据上下文调整候选顺序，全部在本机完成。")
                .font(.caption)
                .foregroundStyle(.secondary)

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
                    Text("模型：\(model.architecture)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("运行模型自检") {
                    vm.runRerankerDiagnostic()
                }
                .disabled(vm.isBusy)

                if let diag = vm.rerankerDiagnosticText {
                    Text(diag)
                        .font(.caption)
                        .foregroundStyle(.purple)
                }
                Button("移除文字重排模型", role: .destructive) {
                    vm.rerankerStore.removeActive()
                    vm.rerankerDiagnosticText = nil
                    vm.rerankerImportStatus = nil
                    vm.refreshAll()
                }
            } else {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("尚未导入模型，当前使用内置词频与上下文排序。")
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
                Label("导入文字重排模型", systemImage: "cpu")
            }
            .disabled(vm.isBusy)
            Text("支持 Q4_0 或 INT8 格式的 ZIP。导入时会检查文件并运行模型自检。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var keyboardPreferencesSection: some View {
        Section("输入与外观") {
            Picker("中文输入模式", selection: $vm.settings.chineseMode) {
                ForEach(MigalaInputMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .onChange(of: vm.settings.chineseMode) { _ in vm.saveSettings() }
            if vm.settings.chineseMode.isFourteen {
                Text("轻点输入整组，左滑或右滑选对应字母。点左侧拼音锁定读音。")
                    .font(.caption).foregroundStyle(.secondary)
            }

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

            Toggle("自动联想词", isOn: $vm.settings.nextWordPredictionEnabled)
                .onChange(of: vm.settings.nextWordPredictionEnabled) { _ in vm.saveSettings() }

            Group {
                Toggle("双拼键帽助记（14 / 26 键）", isOn: $vm.settings.shuangpinHints)
                    .onChange(of: vm.settings.shuangpinHints) { _ in vm.saveSettings() }

                if vm.settings.shuangpinHints {
                    Toggle("整键韵母", isOn: $vm.settings.wholeFinals)
                        .onChange(of: vm.settings.wholeFinals) { _ in vm.saveSettings() }
                    NavigationLink {
                        highlightPicker
                    } label: {
                        LabeledContent("韵母高亮颜色", value: vm.settings.finalHighlight.label)
                    }
                }

                Toggle("九宫格与符号助记", isOn: $vm.settings.showKeyHints)
                    .onChange(of: vm.settings.showKeyHints) { _ in vm.saveSettings() }
            }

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
        Section("词库与备份") {
            Text("九宫格键位方案：\(vm.currentSchemeName)")
                .font(.subheadline)
            Text("键位、常用短语和个人词库可与 Android 互通。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("导入九宫格双拼键位 JSON") { vm.beginImport(.customSchemeJson) }
            Button("导出九宫格双拼键位 JSON") { vm.prepareSchemeExport() }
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
