# 天枢输入法（Tianshu IME v1.2.2）iOS 客户端架构与构建指南

## 1. 核心架构与「不跳转离线语音识别」设计

针对 iOS 第三方键盘扩展（`UIInputViewController`）禁止直接访问麦克风硬件以及 **约 60–70 MB 系统级 Jetsam 内存红线** 的硬约束，天枢输入法 iOS 端实现了 **双通道免跳转纯本地离线语音识别架构（`MigalaJumpFreeVoice`）**：

```mermaid
flowchart LR
    subgraph EXT["MigalaKeyboardExtension (< 30 MB Dirty RAM)"]
        KB["KeyboardCanvasView (九宫格/26键/沉浸语音面板)"]
        INTENT["iOS 18+ SwiftUI Button(intent: StartVoiceDictationIntent)"]
        VCLIENT["KeyboardVoiceClient (< 200 KB)"]
    end

    subgraph IPC["App Group (group.org.zacard.migalaime) + Darwin 通知"]
        CMD["command.json + org.zacard.migalaime.voice.cmd (< 2 ms)"]
        STATE["daemon_state.json (15Hz 波形振幅 + 心跳)"]
        RING["segments.json (32 条有序转写结果环形队列)"]
    end

    subgraph HOST["MigalaHostApp + 灵动岛 LiveActivity"]
        DAEMON["JumpFreeVoiceDaemon (隐私门控 AVAudioEngine 16kHz)"]
        SHERPA["SherpaOnnxAsrEngine (SenseVoice-Small int8 + Silero VAD)"]
        APPLE["AppleOnDeviceSpeechEngine (requiresOnDeviceRecognition = true)"]
        ISLAND["MigalaVoiceWidgetExtension (Dynamic Island 实时状态与结束按钮)"]
    end

    INTENT -->|"openAppWhenRun = false (冷启动零跳转后台唤醒)"| DAEMON
    KB --> VCLIENT <--> CMD <--> DAEMON
    DAEMON --> STATE --> VCLIENT
    DAEMON --> SHERPA & APPLE --> RING --> VCLIENT -->|"textDocumentProxy.insertText()"| KB
    DAEMON --> ISLAND
```

### 双通道免跳转工作流
1. **iOS 18+ 冷启动直接零跳转唤醒（`AudioRecordingIntent` + `LiveActivityIntent`）**：
   - 当后台守护进程尚未运行时，键盘顶部麦克风按钮自动挂载透明 `StartVoiceDictationIntent`（`openAppWhenRun = false`）。
   - 用户点击 `🎤` 瞬间，系统直接在后台拉起 `MigalaHostApp`（**不切走当前聊天界面**），同步点亮灵动岛 `LiveActivity` 并启动 16 kHz 本地录音与端侧 ASR，转写结果经 App Group + Darwin Notification 实时回传键盘上屏。
2. **后台热待命毫秒级响应（支持短按 `🎤` 连续听写 + 长按 `空格键` 按住说话，兼容 iOS 16 / 17 / 18+）**：
   - 守护进程激活后进入可配置的保活窗口（`智能 3 分钟` / `畅聊 15 分钟` / `常驻免跳转`）。
   - **严格隐私门控**：处于 `.standby` 待命状态时，音频回调在 `O(1)` 时间内直接丢弃帧，不拷贝、不缓存、不落盘；仅当键盘发出带序列号的 `startDictation` / `startPushToTalk` 指令时才放行音频送入本地识别引擎。
   - 热待命期间，无论是短按 `🎤`（Silero VAD 自动断句）还是在中文/英文键盘**长按空格键按住说话、松手即上屏（左滑/上滑取消）**，延迟均 `< 5 ms` 且 **100% 零界面跳转**。
3. **双离线语音引擎无缝切换**：
   - **主推跨端通用引擎（`SherpaOnnxAsrEngine`）**：直接加载与 Android 100% 通用的 `SenseVoice-Small int8` 或 `Whisper` + `silero_vad.onnx` 本地 `.zip` 包。
   - **开箱即用兜底引擎（`AppleOnDeviceSpeechEngine`）**：未导入 200 MB 模型包前，可直接使用 iOS 本地神经网络引擎（强制锁定 `requiresOnDeviceRecognition = true`，拒绝一切云端回退）。

---

## 2. 目录与模块划分

```text
platforms/ios/
├── Package.swift                       # SwiftPM 包定义（支持 macOS 直接运行全量单测与 iOS 构建）
├── project.yml                         # XcodeGen 工程规格
├── MigalaIME.xcodeproj/                # 开箱即用的 Xcode 工程（含三大 Target）
├── Sources/
│   ├── CMigalaFFI/                     # Rust migala-ffi C-ABI 模块映射
│   ├── CSherpaOnnx/                    # sherpa-onnx v2.0.3 官方 C-API 头文件模块
│   ├── MigalaCoreKit/                  # 引擎桥接、10ms 防抖神经重排、跨端词库/键位/ZIP 安全解压、九宫格/26键布局引擎
│   ├── MigalaJumpFreeVoice/            # 免跳转语音 IPC 总线、VAD 分段管线、Sherpa/原生离线双引擎、后台守护与 AppIntents
│   └── MigalaUI/                       # 低内存 CoreGraphics 键盘画布、UIInputViewController 与 SwiftUI 宿主设置页
├── Apps/
│   ├── MigalaHostApp/                  # iOS 宿主 App（启用向导、免跳转语音中心、测试沙盒、模型与词库导入导出）
│   ├── MigalaKeyboardExtension/        # 第三方键盘扩展（峰值脏内存 < 30 MB，内存告警即时释放重排模型）
│   └── MigalaVoiceWidgetExtension/     # 灵动岛与锁屏 Live Activity 扩展
└── Tests/
    ├── MigalaCoreKitTests/             # 双拼/全拼/超级简拼/混输/逐字改音/ZIP/TSV/布局全链路测试
    └── MigalaJumpFreeVoiceTests/       # 免跳转语音守护、隐私门控、VAD 强切续接、短按与长按空格上屏端到端测试
```

---

## 3. 本地构建与测试

### 3.1 无 Xcode 环境下的全量核心与免跳转语音测试（macOS Command Line Tools 即可运行）

```sh
# 1. 编译宿主静态库并准备共享词典与键位资源
./scripts/build_ios_xcframework.sh --host-only

# 2. 运行 SwiftPM 全量单测与真引擎验证套件（直连真实 sys_dict.bin 与 Rust 内核）
cd platforms/ios
swift run -Xlinker -L../../target/release -Xlinker -lmigala_ffi MigalaVerify

# 3. 执行 iOS 100% 零联网静态与隐私清单合规审计
cd ../..
python3 scripts/verify_ios_zero_network.py
```

### 3.2 Xcode 真机 / 模拟器完整构建

```sh
# 1. 构建真机 + Apple Silicon 模拟器的 MigalaFFI.xcframework
./scripts/build_ios_xcframework.sh --ios-required

# 2. （可选）编译 sherpa-onnx v2.0.3 iOS XCFramework 以启用 SenseVoice-Small / Whisper ONNX 模型
./scripts/fetch_sherpa_ios.sh --ios

# 3. 打开 Xcode 工程，在 Signing & Capabilities 中配置个人或团队签名与 App Group (group.org.zacard.migalaime)
open platforms/ios/MigalaIME.xcodeproj
```
