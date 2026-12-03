# 天枢输入法（Tianshu IME · v1.2.4）

> ### 💬 写在前面（纯小白 + AI 折腾出来的作品，求轻喷 & 欢迎大佬接力！）
>
> 先坦白交代：**作者本人是一个完全不懂代码的纯小白**，整个项目从头到尾都是靠 AI 写出来的。
>
> 做这个输入法的初衷特别简单——我自己一直习惯用**九宫格双拼**（而且希望能完全离线、不联网保护隐私），但在市面上找了一圈实在没找到趁手的方案，干脆自己瞎琢磨产品方向和功能点，一步步让 AI 帮我敲了出来。
>
> 因为完全不懂技术底层，里面的架构设计、代码写法乃至实现思路肯定有很多外行甚至不合理的地方，**恳请路过的各位大佬多包涵、手下留情不要喷 🙏**。开源出来一方面是分享给同样喜欢九宫格双拼的朋友，另一方面也真心**希望能有感兴趣的大神帮忙指点、提交 PR 或接力继续完善**！
>
> **📌 当前可用状态说明：**
> - **Android 端**：目前日常打字、词库与离线语音**基本已经可以正常使用了**（可直接去 [Releases](https://github.com/zhaoxinqing/tianshu-ime/releases) 下载安装包体验）；
> - **iOS 端**：虽然搭好了框架并能编译打包（见 `ios` 分支与 Releases），但**目前还存在一些问题有待修复和打磨**，非常欢迎熟悉 iOS 键盘扩展开发的大佬帮忙看看！

---

一款 **100% 零网络请求、零信息收集** 的纯本地双端输入法（**Android 首发验证 → iOS 共享内核跟进**）：
- **跨端共享 Rust 核心引擎（`crates/migala-core`）**：九宫格天枢双拼（兼容米旮旯3映射，搭载 33.3 万条现代白霜词库 + 4 万条离线英文高频联想词库，支持整句连打、超级简拼、中英混输、英文缩写/错拼容错补全、11 组模糊音、自动联想词），搭配 **Qwen3-0.6B 知识蒸馏超轻量 `Q4_0` 本地端侧模型（压缩包约 19 MB，零 GC `mmap` 推理 `< 4ms`）**，一套内核同时输出 Android JNI 与 iOS `XCFramework`。
- **端侧大模型离线语音输入**：基于 `sherpa-onnx`（主推 `SenseVoice-Small int8` + `Silero VAD`，兼容 `Whisper`），通过系统文件选择器纯离线导入通用模型包，支持短按 VAD 自动断句与长按松手即上屏。
- **极简核心 + 扩展预留**：首版聚焦核心打字与离线语音，底层在 Rust 内核与平台 UI 层同步预留面板插件、候选过滤管线、语音后处理与单手/主题扩展接口；词库与配置双端互通。

## 文档索引
- [项目开发文档（PRD 与跨端技术架构规格 v1.1）](docs/项目开发文档.md)
- [iOS 客户端架构与免跳转离线语音构建指南](platforms/ios/README.md)
- [Android 离线语音模型与设备验收](docs/android-m3-voice.md)
- [Android 本地备份、键位与 Release 签名](docs/android-m4-local-assets.md)

## iOS 本地构建与测试（免跳转离线语音）

iOS 端共享同一套 `crates/migala-core` 原生内核与离线资产（`sys_dict.bin`、`migala3.json`、`.migala-userdict.tsv`、`SenseVoice-Small int8` 模型包），并通过 **`AudioRecordingIntent` + 灵动岛 `LiveActivity` + 隐私门控后台热待命 + App Group / Darwin 通知** 实现**不跳转离开聊天界面的离线语音输入**（支持短按 `🎤` 连续 VAD 听写与长按「空格键」按住说话松手即上屏）。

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
