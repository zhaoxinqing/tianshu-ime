# 天枢输入法（Tianshu IME · v1.2.16）

一款完全本地运行的中文输入法，支持九宫格天枢双拼、26 键全拼、中英混输、端侧文字重排和按需语音输入。

## 主要功能

- **14 键全拼与双拼**　轻点输入整组，左右滑选精确字母，长按滑选数字或大小写字母。点工具栏键盘图标直接选择布局和方案。输入完整音节后，点候选栏右侧的下箭头，在左栏连续选音或分段选词。点上箭头收起并保留输入，点「清空」取消本次输入。

- **[全键双拼与键帽助记](docs/qwerty-shuangpin.md)**：小鹤、自然码、微软、搜狗、智能 ABC、拼音加加；输入声母后，14 键和 26 键默认在原位高亮可用韵母。设置中可选高亮颜色，开启「整键韵母」后放大居中显示。
- **符号与小数点**　「符」跟随中英文键盘，数字后输入「。」会自动转成英文小数点。
- **滑动光标**　轻点「编辑」打开面板，长按后左右拖动光标，松手停止。
- **九宫格双拼与 26 键全拼**：兼容米旮旯 3 映射，支持整句连打、超级简拼、中英混输、模糊音和个人词库。
- **端侧文字重排**：使用本地 Qwen3 蒸馏模型改善候选顺序，不上传输入内容。
- **按需语音输入**：长按空格说话，松手直接上屏并释放麦克风。Android 可使用 SenseVoice 或 Whisper，iOS 使用系统内置的端侧识别。
- **双端数据互通**：自定义键位、常用短语和个人词库可在 Android 与 iOS 间备份、导入和合并。

## 下载与支持

- 下载：[GitHub Releases](https://github.com/zhaoxinqing/tianshu-ime/releases)
- Android：支持直接安装正式签名 APK。
- iOS：支持 iOS 16.0 及以上版本。安装后，请在系统设置中添加天枢键盘并开启「允许完全访问」。

本项目不发起网络请求，也不收集输入内容。语音识别、文字重排和个人词库均在设备本地完成。

## 文档索引
- [项目开发文档（PRD 与跨端技术架构规格 v1.1）](docs/项目开发文档.md)
- [iOS 客户端架构与免跳转离线语音构建指南](platforms/ios/README.md)
- [Android 离线语音模型与设备验收](docs/android-m3-voice.md)
- [Android 本地备份、键位与 Release 签名](docs/android-m4-local-assets.md)

## iOS 本地构建与测试（键盘内按需语音）

iOS 端共享 `crates/migala-core` 原生内核与离线资产（`sys_dict.bin`、`migala3.json`、`.migala-userdict.tsv`），使用隐藏 `WKWebView` 的 `getUserMedia` 在键盘内按需采音，并由 Apple `SFSpeechRecognizer` 强制端侧识别。普通打字时不占用麦克风，长按空格松手即上屏。

```sh
# 1. 编译宿主静态库并执行 Swift 全量核心与免跳转语音测试 + 零联网静态审计
./scripts/build_ios_xcframework.sh --host-only
(cd platforms/ios && swift run -Xlinker -L../../target/release -Xlinker -lmigala_ffi MigalaVerify)
python3 scripts/verify_ios_zero_network.py

# 2. 在安装完整 Xcode 的环境中打包 MigalaFFI.xcframework 并打开工程
./scripts/build_ios_xcframework.sh --ios-required
./scripts/fetch_sherpa_ios.sh --ios
open platforms/ios/MigalaIME.xcodeproj
```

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
./scripts/fetch_sherpa_android.sh

cd platforms/android
printf 'sdk.dir=%s\n' "$ANDROID_HOME" > local.properties
./gradlew :app:assembleDebug
```

APK 位于 `platforms/android/app/build/outputs/apk/debug/app-debug.apk`。安装后，在宿主启用向导依次进入系统设置、启用并选择天枢输入法，再用测试沙盒体验普通文本、数字和密码输入。设置页可通过系统文件选择器导入或导出键位 JSON、备份或合并用户词库，以及管理离线语音与端侧语言模型。

### Android 测试与离线复现

在 `platforms/android` 运行 `./gradlew :app:check testDebugUnitTest`。`check` 运行应用 Debug/Release 单测、Lint 和合并清单权限检查，根项目的 `testDebugUnitTest` 也运行键盘模块的 Debug 单测。应用测试通过宿主 Cargo 编译的 JNI 库访问临时 SQLite，APK 构建使用 NDK 交叉编译的 Android 库。Robolectric 使用宿主 JVM，安装、系统输入法切换和设备 ABI 装载需在 Android 上核验。

联网环境使用默认仓库执行一次构建和测试，可缓存 Gradle Wrapper 8.9、Gradle 依赖、Cargo crate 及各目标的标准库。Robolectric 4.14.1 还需要以下 Maven 工件，SDK JAR 由测试 JVM 解析，单独使用 Gradle `--offline` 无法禁用这一路下载。

| 工件 | 离线放置方式 |
| --- | --- |
| `org.robolectric:nativeruntime-dist-compat:1.0.16` | 可沿用 Gradle 的 Maven Central 缓存。也可将 JAR 和 POM 放进自选本地 Maven 仓库，保持 `org/robolectric/nativeruntime-dist-compat/1.0.16/` 目录结构。 |
| `org.robolectric:android-all-instrumented:11-robolectric-6757853-i7` | 将原名 JAR 放入自选的 Robolectric SDK 目录，供 API 30 编辑器兼容路径测试使用。 |
| `org.robolectric:android-all-instrumented:14-robolectric-10818077-i7` | 将原名 JAR 放入自选的 Robolectric SDK 目录，供 API 34 测试使用。 |
| `org.robolectric:android-all-instrumented:15-robolectric-12650502-i7` | 将原名 JAR 放入同一目录，供 compileSdk 35 的资源加载使用。 |

从可信 Maven 仓库预取缺失的工件并核对发布校验值。指定本机目录后运行下列命令。已在 Gradle 的 Maven Central 缓存中解析过 `nativeruntime-dist-compat` 时，可以省略 `migala.robolectric.mavenRepo`。这两个参数仅用于本项目，测试不需要全局 Gradle 初始化脚本。

```sh
CARGO_NET_OFFLINE=true ./gradlew --offline \
  -Pmigala.robolectric.mavenRepo="$MIGALA_LOCAL_MAVEN" \
  -Pmigala.robolectric.sdkDir="$MIGALA_ROBOLECTRIC_SDKS" \
  :app:assembleDebug :app:check testDebugUnitTest
```

仅离线打包时，使用 `CARGO_NET_OFFLINE=true ./gradlew --offline :app:assembleDebug`，需已有标准 Gradle 和 Cargo 构建缓存。

## 开源许可与致谢（License & Acknowledgements）

本项目基于 **[GNU General Public License v3.0 (GPL-3.0)](LICENSE)** 协议发布。

致谢以下优秀的开源项目与公开模型：
- [rime-frost（白霜拼音 / 白霜词库）](https://github.com/gaboolic/rime-frost) & [rime-ice（雾凇拼音）](https://github.com/iDvel/rime-ice)（GPL-3.0）：现代中文词表与 7.4 亿字语料归一化词频底座
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)（Apache-2.0）：端侧离线语音识别与 Silero VAD 推理引擎
- [Qwen/Qwen3-0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) & [uer/gpt2-distil-chinese-cluecorpussmall](https://huggingface.co/uer/gpt2-distil-chinese-cluecorpussmall)（Apache-2.0）：端侧超轻量口语语义模型的蒸馏教师与初始化底座
