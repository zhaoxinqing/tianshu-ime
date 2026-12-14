<h1 align="center">天枢输入法 · Tianshu IME</h1>

<p align="center">一款纯本地、零联网的 Android 和 iOS 中文输入法。</p>

<p align="center">
  <a href="https://github.com/zhaoxinqing/tianshu-ime/releases/latest"><img src="https://img.shields.io/github/v/release/zhaoxinqing/tianshu-ime?label=Release" alt="最新发布版本"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue" alt="GPL-3.0 开源许可"></a>
</p>

> **关于这个项目**
>
> 天枢输入法是一个「纯小白 + 纯 AI 协作」的项目。作者不是职业程序员，最初只是想做一款自己用得顺手的九宫格双拼输入法。从产品想法、需求梳理到编码、测试和持续迭代，每一步都借助 AI 完成。项目仍在打磨，欢迎反馈问题或贡献代码。

## 主要功能

- **14 键全拼与双拼**　轻点输入整组，左右滑选精确字母，长按滑选数字或大小写字母。点工具栏键盘图标直接选择布局和方案。

- **[全键双拼与键帽助记](docs/qwerty-shuangpin.md)**　可选小鹤、自然码、微软、搜狗、智能 ABC、拼音加加；按首键后突出可用韵母，助记可独立关闭。
- **中文输入**　支持九宫格天枢双拼（兼容米旮旯 3 键位）、九宫格全拼和 26 键全拼，可整句输入、使用简拼和逐字改音。九宫格双拼输完完整编码后，展开候选可逐字按首笔筛选。
- **中英混输**　支持英文补全和常见拼写纠错。用户词库在本机学习，可手动备份和导入。
- **端侧文字重排**　使用上下文调整候选顺序。导入可选的文字重排模型后即可启用，基础打字可直接使用内置词库。
- **按需离线语音**　Android 使用本地导入的语音模型，iOS 使用系统离线中文语音包。

## 下载

当前版本为 **[v1.2.10](https://github.com/zhaoxinqing/tianshu-ime/releases/tag/v1.2.10)**。

| 文件 | 用途 |
| --- | --- |
| [Android APK](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.10/tianshu-ime-v1.2.10-release.apk) | 正式签名安装包，适用于 Android 8.0 及以上 |
| [iOS IPA](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.10/TianshuIME-iOS-v1.2.10-build141.ipa) | Build 141，适用于 iOS 16.0 及以上，需用 SideStore 等工具重签安装 |
| [文字重排模型 ZIP](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.10/tianshu-qwen3-distil-q4.zip) | 双端通用，按需导入，约 19 MiB |
| [SHA256SUMS.txt](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.10/SHA256SUMS.txt) | APK、IPA 和模型 ZIP 的 SHA-256 校验值 |

## 快速开始

### Android

1. 安装 APK 并打开天枢输入法，在「快速启用」中进入系统设置启用键盘，再选择天枢输入法。
2. 在「输入测试沙盒」试打，按习惯选择九宫格双拼、九宫格全拼、14 键或 26 键全拼、双拼。
3. 需要语音时，按[离线语音指南](docs/android-m3-voice.md)准备 SenseVoice 或 Whisper 模型 ZIP，在 App 中导入并授权麦克风。

### iOS

1. 安装后，前往「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」，添加天枢键盘。
2. 点开天枢键盘并开启「允许完全访问」，让键盘与主 App 共享词库、模型和设置。在输入框中用地球键切换到天枢键盘。
3. 需要语音时，先在 App 的「语音输入」中确认麦克风和语音识别权限，以及系统离线中文语音包状态。语音包尚未就绪时，先用系统键盘听写一次。准备好后，在天枢键盘长按空格说话，松手上屏。

### 导入文字重排模型

将下载的 ZIP 原样保存在设备上。Android 在 App 的「文字重排模型」中导入，iOS 在 App 的「文字智能」中导入。导入成功后，打开相应的重排开关。

## 本地与隐私

打字、候选排序、用户词库学习和语音识别均在设备上处理。天枢输入法不上传输入内容、录音或用户词库。安装包和模型可提前下载到设备，准备完成后日常使用无需联网。

## 文档

- [项目设计与跨端架构](docs/项目开发文档.md)
- [Android 离线语音模型与验收](docs/android-m3-voice.md)
- [Android 本地备份、键位与发布签名](docs/android-m4-local-assets.md)

## 许可与反馈

项目采用 [GPL-3.0](LICENSE) 开源许可。感谢 [白霜拼音](https://github.com/gaboolic/rime-frost)、[雾凇拼音](https://github.com/iDvel/rime-ice)、[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)、[Qwen3-0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) 和 [中文 GPT-2 蒸馏模型](https://huggingface.co/uer/gpt2-distil-chinese-cluecorpussmall) 提供的词库、引擎或模型。

欢迎通过 [GitHub Issues](https://github.com/zhaoxinqing/tianshu-ime/issues) 反馈问题。请附上设备型号、系统版本、天枢版本和复现步骤，提交前请移除个人输入内容。
