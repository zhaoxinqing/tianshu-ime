import AVFoundation
import MigalaCoreKit
import MigalaJumpFreeVoice
import Speech
import SwiftUI
import UIKit

@MainActor
struct HostDictationSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @StateObject private var dictation: HostDictation

    init(container: AppGroupContainer) {
        _dictation = StateObject(wrappedValue: HostDictation(container: container))
    }

    var body: some View {
        Section("离线听写") {
            Text("听写完成后，切回原输入框，在天枢键盘点麦克风，再点「插入结果」。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            switch dictation.phase {
            case .idle:
                Button {
                    guard scenePhase == .active else { return }
                    dictation.start()
                } label: {
                    Label("开始听写", systemImage: "mic")
                }
            case .starting, .finishing:
                ProgressView(dictation.phase == .starting ? "正在准备听写…" : "正在完成识别…")
            case .recording, .ready:
                Text(dictation.phase == .recording ? "正在听写" : "录音已结束")
                Button {
                    dictation.finish()
                } label: {
                    Label("完成听写", systemImage: "stop.circle")
                }
            }
            if dictation.phase != .idle {
                Button("取消本次听写", role: .cancel) { dictation.cancel() }
            }
            if !dictation.transcript.isEmpty {
                Text(dictation.transcript)
                    .textSelection(.enabled)
            }
            if let message = dictation.message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if dictation.showPermissionSettings {
                Button("打开权限设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background || (phase == .inactive && dictation.phase != .starting) {
                dictation.cancelForLeavingForeground()
            }
        }
        .onDisappear { dictation.cancelForLeavingForeground() }
    }
}

@MainActor
private final class HostDictation: ObservableObject {
    enum Phase { case idle, starting, recording, ready, finishing }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = ""
    @Published private(set) var message: String?
    @Published private(set) var showPermissionSettings = false

    private let store: PendingDictationStore
    private let speech = AppleOnDeviceSpeechEngine()
    private let audioSession = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var isAudioSessionActive = false
    private var run: UUID?
    private var durationLimit: Task<Void, Never>?
    private var audioConfigurationObserver: NSObjectProtocol?
    private var audioObservers: [NSObjectProtocol] = []

    init(container: AppGroupContainer) {
        store = PendingDictationStore(container: container)
        let center = NotificationCenter.default
        audioObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession, queue: .main) { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      type == AVAudioSession.InterruptionType.began.rawValue else { return }
                Task { @MainActor in self?.stopForAudioEvent("系统中断了录音，请在音频恢复后重新开始。") }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: audioSession, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stopForAudioEvent("系统音频服务已重置，请重新开始听写。") }
            },
        ]
    }

    deinit {
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func start() {
        guard phase == .idle else { return }
        let id = UUID()
        run = id
        transcript = ""
        message = nil
        showPermissionSettings = false
        phase = .starting
        Task {
            let micGranted = await withCheckedContinuation { continuation in
                audioSession.requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard run == id else { return }
            guard micGranted else {
                cancel(message: "请允许天枢访问麦克风，再开始听写。")
                showPermissionSettings = true
                return
            }
            let speechStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard run == id else { return }
            guard speechStatus == .authorized else {
                if speechStatus == .restricted {
                    cancel(message: "这台设备限制了语音识别。")
                } else {
                    cancel(message: "请允许天枢使用语音识别，再开始听写。")
                    showPermissionSettings = true
                }
                return
            }
            // Permission alerts can leave the scene inactive until their dismissal animation finishes.
            for _ in 0..<12 where run == id && UIApplication.shared.applicationState == .inactive {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard run == id else { return }
            guard UIApplication.shared.applicationState == .active else {
                cancel(message: "回到天枢主 App 后，请再点一次「开始听写」。")
                return
            }
            beginRecording(id: id)
        }
    }

    private func beginRecording(id: UUID) {
        let onBuffer: (AVAudioPCMBuffer) -> Void
        do {
            onBuffer = try speech.start { [weak self] text, isFinal in
                guard let self, self.run == id else { return }
                self.transcript = text
                if isFinal, self.phase == .recording {
                    self.stopAudio()
                    self.phase = .ready
                }
            } onFailure: { [weak self] error in
                guard let self, self.run == id else { return }
                self.cancel(message: Self.errorMessage("系统端侧识别已停止，请重新听写", error))
            }
        } catch {
            cancel(message: error.localizedDescription)
            return
        }

        do {
            try audioSession.setCategory(.record, mode: .measurement)
            try audioSession.setActive(true)
            isAudioSessionActive = true
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard audioSession.isInputAvailable, format.sampleRate > 0, format.channelCount > 0 else {
                cancel(message: "当前没有可用的麦克风输入。请检查录音设备或音频路线后重试。")
                return
            }
            Self.installAudioTap(on: input, format: format, onBuffer: onBuffer)
            self.engine = engine
            audioConfigurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.run == id else { return }
                    self.stopForAudioEvent("录音设备的配置已变更，请重新开始听写。")
                }
            }
            try engine.start()
            phase = .recording
            durationLimit = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard !Task.isCancelled, let self, self.run == id, self.phase == .recording else { return }
                self.stopAudio()
                self.phase = .ready
            }
        } catch {
            cancel(message: Self.errorMessage("无法启动麦克风，请重试", error))
        }
    }

    private nonisolated static func installAudioTap(
        on input: AVAudioInputNode, format: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in onBuffer(buffer) }
    }

    func finish() {
        guard let id = run, phase == .recording || phase == .ready else { return }
        stopAudio()
        phase = .finishing
        Task {
            do {
                let raw = try await speech.finish() ?? ""
                guard run == id else { return }
                let text = InputSessionCoordinator.dictationTextForCommit(raw)
                guard !text.isEmpty else {
                    cancel(message: "没有识别到可插入的文字，请重新听写。")
                    return
                }
                run = nil
                phase = .idle
                transcript = text
                do {
                    try store.save(text)
                    message = "听写结果已就绪，10 分钟内可从天枢键盘插入一次。"
                } catch {
                    message = "无法与天枢键盘共享结果。可以长按上方文字手动复制。"
                }
            } catch {
                guard run == id else { return }
                cancel(message: Self.errorMessage("系统端侧识别失败，请重试", error))
            }
        }
    }

    func cancel(message: String? = "已取消本次听写。") {
        run = nil
        stopAudio()
        speech.cancel()
        transcript = ""
        self.message = message
        phase = .idle
    }

    func cancelForLeavingForeground() {
        if phase != .idle { cancel(message: "离开天枢主 App，已取消本次听写。") }
    }

    private func stopForAudioEvent(_ message: String) {
        if phase == .recording { cancel(message: message) }
    }

    private func stopAudio() {
        durationLimit?.cancel()
        durationLimit = nil
        if let observer = audioConfigurationObserver {
            NotificationCenter.default.removeObserver(observer)
            audioConfigurationObserver = nil
        }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        if isAudioSessionActive {
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            isAudioSessionActive = false
        }
    }

    private static func errorMessage(_ prefix: String, _ error: Error) -> String {
        let underlying = error as NSError
        return "\(prefix)（\(underlying.domain) \(underlying.code)）。"
    }
}
