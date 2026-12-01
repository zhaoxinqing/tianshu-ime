# Migala IME（米旮旯输入法）

一款 **100% 零网络请求、零信息收集** 的纯本地双端输入法（**Android 首发验证 → iOS 共享内核跟进**）：
- **跨端共享 Rust 核心引擎（`crates/migala-core`）**：自研「米旮旯3」十键双拼解码器（支持整句连打、左侧标点/拼音组合筛选栏、可开关助记与本地 JSON 键位自定义），零 GC、`mmap` 词典极低内存占用，一套内核同时输出 Android JNI 与 iOS `XCFramework`。
- **端侧大模型离线语音输入**：基于 `sherpa-onnx`（主推 `SenseVoice-Small int8` + `Silero VAD`，兼容 `Whisper`），通过系统文件选择器纯离线导入通用模型包，支持短按 VAD 自动断句与长按松手即上屏。
- **极简核心 + 扩展预留**：首版聚焦核心打字与离线语音，底层在 Rust 内核与平台 UI 层同步预留面板插件、候选过滤管线、语音后处理与单手/主题扩展接口；词库与配置双端互通。

## 文档索引
- [项目开发文档（PRD 与跨端技术架构规格 v1.1）](docs/项目开发文档.md)

## Android 本地构建

使用 JDK 17、Rustup 和 Android SDK 命令行工具。构建会通过 NDK Clang 生成两种 ABI 的 Rust JNI 库，并打包共享词典与键位方案。

```sh
# macOS / Homebrew
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
export ANDROID_HOME=/opt/homebrew/share/android-commandlinetools
export ANDROID_SDK_ROOT="$ANDROID_HOME"
sdkmanager --licenses
sdkmanager 'platform-tools' 'platforms;android-35' 'build-tools;35.0.0' 'ndk;27.2.12479018'
rustup target add aarch64-linux-android x86_64-linux-android

cd platforms/android
printf 'sdk.dir=%s\n' "$ANDROID_HOME" > local.properties
./gradlew :app:assembleDebug :app:check testDebugUnitTest
```

APK 位于 `platforms/android/app/build/outputs/apk/debug/app-debug.apk`。安装后，从宿主页打开系统输入法设置，启用并选择米旮旯输入法，然后用测试沙盒体验文本、数字和密码输入。
