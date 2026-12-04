import AVFoundation
import MigalaCoreKit
import MigalaJumpFreeVoice
import Speech
import SwiftUI
import UIKit

@MainActor
struct HostDictationSection: View {
    @Environment(\.openURL) private var openURL
    @ObservedObject var dictation: HostDictation

    var body: some View {
        Section("键盘离线听写") {
            Text("开启后切回输入框，长按天枢键盘的空格，看到「正在听写」后说话，松手上屏。上滑取消。")
                .font(.subheadline)
            Text("听写会话最多保持 3 分钟。会话期间 iOS 会显示麦克风指示，只有键盘发出录音请求时才将音频送去端侧识别。可随时关闭会话。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if dictation.windowID != nil {
                Text(dictation.status)
                    .accessibilityLabel(dictation.status)
                Button("关闭听写会话", role: .destructive) { dictation.stop() }
            } else if dictation.isPreparing {
                ProgressView("正在准备听写…")
                Button("取消开启") { dictation.stop() }
            } else {
                Button {
                    dictation.start()
                } label: {
                    Label("开启 3 分钟键盘听写", systemImage: "mic")
                }
            }
            if let message = dictation.message { Text(message).font(.subheadline) }
            if dictation.showPermissionSettings {
                Button("打开权限设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
    }
}

/// Audio arriving outside a keyboard request is dropped before any recognition or storage.
private final class VoiceAudioGate: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: ((AVAudioPCMBuffer) -> Void)?
    private var deadline: TimeInterval = 0

    func setSink(_ sink: ((AVAudioPCMBuffer) -> Void)?, until deadline: TimeInterval = 0) {
        lock.withLock {
            self.sink = sink
            self.deadline = deadline
        }
    }

    func renew(until deadline: TimeInterval) {
        lock.withLock { self.deadline = deadline }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let sink, ProcessInfo.processInfo.systemUptime < deadline else { return }
            sink(buffer)
        }
    }
}

@MainActor
final class HostDictation: ObservableObject {
    @Published private(set) var windowID: UUID?
    @Published private(set) var isPreparing = false
    @Published private(set) var status = ""
    @Published private(set) var message: String?
    @Published private(set) var showPermissionSettings = false

    private let ipc: VoiceIpcBus
    private let speech = AppleOnDeviceSpeechEngine()
    private let gate = VoiceAudioGate()
    private let audioSession = AVAudioSession.sharedInstance()
    private var audioEngine: AVAudioEngine?
    private var audioSessionActive = false
    private var preparationID: UUID?
    private var timer: Timer?
    private var lastHeartbeat: TimeInterval = 0
    private var requestID: UUID?
    private var processingID: UUID?
    private var pendingAudioSink: ((AVAudioPCMBuffer) -> Void)?
    private var recognitionOutput: (text: String?, error: String?)?
    private var audioConfigurationObserver: NSObjectProtocol?
    private var audioObservers: [NSObjectProtocol] = []
    private var commandObserver: UUID?

    init(container: AppGroupContainer) {
        ipc = VoiceIpcBus(container: container)
        let center = NotificationCenter.default
        audioObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession, queue: .main) { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      type == AVAudioSession.InterruptionType.began.rawValue else { return }
                Task { @MainActor in self?.stopForAudioEvent("系统中断了麦克风，会话已关闭。") }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: audioSession, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stopForAudioEvent("系统音频服务重置，会话已关闭。") }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if self?.isPreparing == true { self?.stop(message: "切回天枢后，请重新开启听写会话。") }
                }
            },
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stopForAudioEvent("设备已锁定，会话已关闭。") }
            },
        ]
        commandObserver = DarwinNotifier.shared.observe(DarwinNotifier.voiceCommand) { [weak self] in
            Task { @MainActor in self?.serviceWindow() }
        }
    }

    deinit {
        timer?.invalidate()
        gate.setSink(nil)
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        if audioSessionActive { try? audioSession.setActive(false, options: .notifyOthersOnDeactivation) }
        if let observer = audioConfigurationObserver { NotificationCenter.default.removeObserver(observer) }
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        if let commandObserver { DarwinNotifier.shared.removeObserver(name: DarwinNotifier.voiceCommand, token: commandObserver) }
    }

    func start() {
        guard UIApplication.shared.applicationState == .active, windowID == nil, !isPreparing else { return }
        let id = UUID()
        preparationID = id
        isPreparing = true
        message = nil
        showPermissionSettings = false
        Task {
            let mic = await withCheckedContinuation { continuation in
                audioSession.requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard preparationID == id else { return }
            guard mic else {
                stop(message: "请在系统设置允许天枢使用麦克风。")
                showPermissionSettings = true
                return
            }
            let authorization = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard preparationID == id else { return }
            guard authorization == .authorized else {
                stop(message: authorization == .restricted ? "这台设备限制了语音识别。" : "请在系统设置允许天枢使用语音识别。")
                showPermissionSettings = authorization != .restricted
                return
            }
            // The authorization callback may precede dismissal of the system permission sheet.
            for _ in 0..<12 where preparationID == id && UIApplication.shared.applicationState == .inactive {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard preparationID == id else { return }
            guard UIApplication.shared.applicationState == .active else {
                stop(message: "切回天枢后，请重新开启听写会话。")
                return
            }
            guard AppleOnDeviceSpeechEngine.isAvailableOnDevice else {
                stop(message: AppleOnDeviceSpeechEngine.offlineUnavailableMessage)
                return
            }
            do {
                try openAudioWindow(id: id)
            } catch {
                stop(message: Self.withError("无法开启听写会话", error))
            }
        }
    }

    private func openAudioWindow(id: UUID) throws {
        _ = try ipc.current()
        try audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
        try audioSession.setActive(true)
        audioSessionActive = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard audioSession.isInputAvailable, format.channelCount > 0, format.sampleRate > 0 else {
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "未找到可用的麦克风输入"])
        }
        Self.installTap(input: input, gate: gate)
        audioEngine = engine
        try engine.start()
        audioConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard self?.windowID == id else { return }
                self?.stopForAudioEvent("音频设备配置已改变，会话已关闭。")
            }
        }
        try ipc.openWindow(id: id)
        lastHeartbeat = ProcessInfo.processInfo.systemUptime
        windowID = id
        preparationID = nil
        isPreparing = false
        status = "会话已开启，请切回输入框。"
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.serviceWindow() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private nonisolated static func installTap(input: AVAudioInputNode, gate: VoiceAudioGate) {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in gate.append(buffer) }
    }

    private func serviceWindow() {
        guard let windowID else { return }
        let now = ProcessInfo.processInfo.systemUptime
        do {
            let state = try ipc.current()
            guard let window = state.window, window.id == windowID, !state.stopRequested else {
                stop(message: state.stopRequested ? "听写会话已关闭。" : "3 分钟听写会话已结束。")
                return
            }
            guard audioEngine?.isRunning == true, audioSession.recordPermission == .granted,
                  SFSpeechRecognizer.authorizationStatus() == .authorized else {
                stop(message: "麦克风或识别服务已停止，请重新开启听写会话。")
                return
            }
            if now - lastHeartbeat >= 0.5 {
                guard try ipc.heartbeat(window: windowID) else { return }
                lastHeartbeat = now
            }
            if requestID != nil, requestID != state.request?.id || state.request?.phase == .failed || state.request?.phase == .result {
                cancelRecognition()
            }
            guard let request = state.request else {
                setWaitingStatus()
                return
            }
            if requestID == request.id, let output = recognitionOutput {
                try ipc.publish(window: windowID, request: request.id, text: output.text, error: output.error)
                cancelRecognition()
                return
            }
            switch request.phase {
            case .recording:
                if now >= request.recordingDeadline {
                    cancelRecognition()
                    try ipc.publish(window: windowID, request: request.id, text: nil, error: "本次听写超时，请松手后重试。")
                    return
                }
                let captureDeadline = min(request.deadline, request.recordingDeadline)
                if requestID == nil {
                    beginRecognition(request: request.id)
                }
                if requestID == request.id, let sink = pendingAudioSink {
                    if try ipc.acknowledge(window: windowID, request: request.id) {
                        gate.setSink(sink, until: captureDeadline)
                        pendingAudioSink = nil
                    } else {
                        cancelRecognition()
                    }
                } else if requestID == request.id {
                    gate.renew(until: captureDeadline)
                }
            case .released:
                if requestID == request.id { finishRecognition(window: windowID, request: request.id) }
                else { try ipc.publish(window: windowID, request: request.id, text: nil, error: "按住空格，等键盘显示正在听写后再说话。") }
            case .failed, .result:
                setWaitingStatus()
            }
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            return
        } catch {
            stop(message: Self.withError("听写会话已关闭", error))
        }
    }

    private func setWaitingStatus() {
        let waiting = "会话已开启，等待键盘听写。"
        if status != waiting { status = waiting }
    }

    private func beginRecognition(request id: UUID) {
        requestID = id
        status = "键盘正在听写。"
        do {
            pendingAudioSink = try speech.start { [weak self] _, isFinal in
                guard isFinal, self?.requestID == id else { return }
                self?.gate.setSink(nil)
            } onFailure: { [weak self] error in
                self?.failRecognition(request: id, message: Self.withError("系统端侧识别失败", error))
            }
        } catch {
            failRecognition(request: id, message: error.localizedDescription)
        }
    }

    private func finishRecognition(window: UUID, request id: UUID) {
        guard processingID == nil else { return }
        gate.setSink(nil)
        processingID = id
        status = "正在本机转写。"
        Task {
            do {
                let raw = try await speech.finish() ?? ""
                guard requestID == id, windowID == window else { return }
                if InputSessionCoordinator.dictationTextForCommit(raw).isEmpty {
                    failRecognition(request: id, message: "没有识别到文字，请重新听写。")
                } else {
                    // Preserve the recognizer output until the keyboard commits it.
                    recognitionOutput = (raw, nil)
                }
            } catch {
                failRecognition(request: id, message: Self.withError("系统端侧识别失败", error))
            }
        }
    }

    private func failRecognition(request id: UUID, message: String) {
        guard requestID == id else { return }
        gate.setSink(nil)
        pendingAudioSink = nil
        speech.cancel()
        recognitionOutput = (nil, message)
    }

    private func cancelRecognition() {
        gate.setSink(nil)
        speech.cancel()
        pendingAudioSink = nil
        requestID = nil
        processingID = nil
        recognitionOutput = nil
    }

    func stop(message: String? = nil) {
        preparationID = nil
        isPreparing = false
        timer?.invalidate()
        timer = nil
        cancelRecognition()
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        if let observer = audioConfigurationObserver {
            NotificationCenter.default.removeObserver(observer)
            audioConfigurationObserver = nil
        }
        if audioSessionActive {
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            audioSessionActive = false
        }
        if let windowID { try? ipc.closeWindow(id: windowID, error: message) }
        windowID = nil
        self.message = message
    }

    private func stopForAudioEvent(_ message: String) {
        if windowID != nil { stop(message: message) }
    }

    private static func withError(_ message: String, _ error: Error) -> String {
        let error = error as NSError
        return "\(message)（\(error.domain) \(error.code)）。"
    }
}
