# 天枢输入法（Tianshu IME v1.2.6）iOS 客户端架构与构建指南

## 1. 键盘内按需语音输入

iOS 第三方键盘扩展（`UIInputViewController`）不能直接启动 `AVAudioEngine` 采音。天枢沿用 Hex 已验证的实现方式：键盘内放一个不可见的 `WKWebView`，由 WebKit 媒体进程在宿主 App 的麦克风权限下执行 `getUserMedia`，转换成 16 kHz 单声道 PCM 后交给 Apple 端侧语音识别。

```mermaid
flowchart LR
    subgraph EXT["MigalaKeyboardExtension (< 30 MB Dirty RAM)"]
        KB["KeyboardCanvasView (九宫格/26键/沉浸语音面板)"]
        WV["隐藏 WKWebView + getUserMedia"]
        ASR["AppleOnDeviceSpeechEngine"]
    end

    KB -->|"按住空格"| WV
    WV -->|"16 kHz Int16 PCM"| ASR
    ASR -->|"textDocumentProxy.insertText()"| KB
```

语音只在用户主动点麦克风或长按空格时采集。松手后会关闭媒体轨道和 `AudioContext`，转写结果直接插入当前输入框。普通打字以及两次录音之间不保持麦克风；iOS 设置不提供外部语音模型导入或后台待命开关。

采集页使用临时 `WKWebsiteDataStore`、全拦截 `WKContentRuleList` 和导航拒绝规则固定断网。识别固定使用 `SFSpeechRecognizer` 的 `requiresOnDeviceRecognition = true`。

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
│   ├── MigalaJumpFreeVoice/            # 语音识别引擎、分段与兼容旧版数据的类型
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


从仓库根目录运行脚本后再构建 Xcode 工程。脚本生成 `Resources/sys_dict.bin`、`Resources/migala3.json` 和 `Resources/StrokeDataLicenses.txt`，并同步 C ABI 头文件。宿主 App 和键盘扩展均打包Rime 五笔画数据的作者署名与许可文本。UIKit 画布需使用 iOS SDK 编译，点击验收需启动 iOS 模拟器。

```sh
# 1. 构建真机 + Apple Silicon 模拟器的 MigalaFFI.xcframework
./scripts/build_ios_xcframework.sh --ios-required

# 2. 打开 Xcode 工程，在 Signing & Capabilities 中配置个人或团队签名与 App Group (group.org.zacard.migalaime)
open platforms/ios/MigalaIME.xcodeproj
```
