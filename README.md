# 天枢输入法 · v1.2.11

天枢是一款在手机上离线运行的中文输入法，支持九宫格、14 键和 26 键。安装后即可用内置词库打字。

**[下载 Android APK](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.11/tianshu-ime-v1.2.11-release.apk)**　·　**[下载 iOS IPA](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.11/TianshuIME-iOS-v1.2.11-build145.ipa)**

Android 8.0 及以上可直接安装签名 APK。iOS 16.0 及以上请用 SideStore 重签安装，保留键盘扩展和语音小组件。

## 用 14 键打出「你好」

点键盘工具栏的键盘图标，选「14 键双拼 · 小鹤双拼」。依次轻点 `BN → UI → GH → CV`，再点候选「你好」。

![小鹤 14 键双拼依次点 BN、UI、GH、CV，选择「你好」上屏。先演示默认原位高亮，再演示开启整键韵母并选择玫红。](docs/images/tianshu-14-xiaohe.gif)

输入声母后，可用韵母默认在原位高亮。想看大字，在天枢设置中开启「整键韵母」，还可以选择「韵母高亮颜色」。动图第二遍用的是玫红。

## 常用操作

- **选方案**　14 键和 26 键都支持全拼及六套双拼，包括小鹤、自然码、微软、搜狗、智能 ABC 和拼音加加。九宫格可选天枢双拼或全拼。
- **精确选字母**　14 键轻点输入整组，向左或向右滑选对应字母。中文键盘长按后滑到数字或英文字母，松手混输。
- **移动光标**　长按「编辑」后左右拖动，松手停止。轻点「编辑」打开编辑面板。
- **输入标点**　点「符」会按当前语言打开「中文常用」或「英文半角」，经「123」进入时也沿用来源语言。点上方分类可手动换页。
- **输入小数**　光标紧邻数字右侧时，手动输入「。」会得到英文小数点，如 `3.14`、`３.１４`。隐私框或无法读取光标前文字时保留原符号。

[正式版说明](https://github.com/zhaoxinqing/tianshu-ime/releases/tag/v1.2.11)　·　[可选文字重排模型](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.11/tianshu-qwen3-distil-q4.zip)　·　[SHA-256 校验值](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.11/SHA256SUMS.txt)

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

> **关于这个项目**
>
> 天枢输入法是一个「纯小白 + 纯 AI 协作」的项目。作者不是职业程序员，最初只是想做一款自己用得顺手的九宫格双拼输入法。从产品想法、需求梳理到编码、测试和持续迭代，每一步都借助 AI 完成。项目仍在打磨，欢迎反馈问题或贡献代码。

## 文档

- [双拼键位与助记](docs/qwerty-shuangpin.md)

- [项目设计与跨端架构](docs/项目开发文档.md)
- [Android 离线语音模型与验收](docs/android-m3-voice.md)
- [Android 本地备份、键位与发布签名](docs/android-m4-local-assets.md)

## 许可与反馈

项目采用 [GPL-3.0](LICENSE) 开源许可。感谢 [白霜拼音](https://github.com/gaboolic/rime-frost)、[雾凇拼音](https://github.com/iDvel/rime-ice)、[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)、[Qwen3-0.6B](https://huggingface.co/Qwen/Qwen3-0.6B) 和 [中文 GPT-2 蒸馏模型](https://huggingface.co/uer/gpt2-distil-chinese-cluecorpussmall) 提供的词库、引擎或模型。

欢迎通过 [GitHub Issues](https://github.com/zhaoxinqing/tianshu-ime/issues) 反馈问题。请附上设备型号、系统版本、天枢版本和复现步骤，提交前请移除个人输入内容。
