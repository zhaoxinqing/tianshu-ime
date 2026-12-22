# 天枢输入法 · v1.2.16

天枢是一款离线中文输入法，内置词库，支持全拼和双拼。

**[下载 Android APK](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/tianshu-ime-v1.2.16-release.apk)** · **[下载 iOS IPA](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/TianshuIME-iOS-v1.2.16-build150.ipa)**

**14 键 · 小鹤双拼**　「天气」排在候选栏首位，字母下方的可用韵母以蓝色原位高亮。点候选栏右侧的下箭头，可在左栏连续选音、滑动浏览或分段选词。点上箭头收起并保留输入，点「清空」取消本次输入。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-14-xiaohe.png"><img src="docs/images/tianshu-14-xiaohe.png" width="560" alt="14 键输入 tian 和 QW，候选有天气、天文、甜味，字母下方的可用韵母以蓝色高亮"></a>

**14 键 · 整键韵母**　在 BN 键上左滑选 b。再点正中的「eng ang」键，候选栏里就有「崩」和「帮」。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-14-xiaohe-b-finals.png"><img src="docs/images/tianshu-14-xiaohe-b-finals.png" width="560" alt="14 键小鹤双拼选中 b，候选有被、吧、把。eng 和 ang 同键，ER、TY、L、ZX 四键变灰"></a>

**26 键 · 默认高亮**　用小鹤双拼输入 b，G、H 下方的 eng、ang 以蓝色高亮。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-26-xiaohe-b-default.png"><img src="docs/images/tianshu-26-xiaohe-b-default.png" width="560" alt="26 键小鹤双拼输入 b，前三个候选是被、吧、把，G 键下方的 eng 和 H 键下方的 ang 原位高亮"></a>

**26 键 · 整键韵母**　同样输入 b，G、H 两键直接显示玫红色的 eng、ang，分别拼出 beng 和 bang。不能相拼的键变灰。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-26-xiaohe-b-finals.png"><img src="docs/images/tianshu-26-xiaohe-b-finals.png" width="560" alt="26 键小鹤双拼开启整键韵母，输入 b 后有 16 键显示玫红色韵母，另 10 键变灰"></a>

**九宫格 · 天枢双拼**　九个大键居中，常用标点在左，退格和换行在右。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-9-tianshu.png"><img src="docs/images/tianshu-9-tianshu.png" width="490" alt="深色九宫格，数字和字母下方标有韵母，左侧依次是逗号、句号、问号和叹号"></a>

**语音输入 · iOS 界面示例**　长按空格说话，松开上屏。图中字幕来自 SenseVoice 对合成语音的离线转写。

<a href="https://raw.githubusercontent.com/zhaoxinqing/tianshu-ime/main/docs/images/tianshu-voice-preview.png"><img src="docs/images/tianshu-voice-preview.png" width="560" alt="语音面板显示正在录音、松开上屏，转写示例为「今天天气真好，我们去公园散步吧。」"></a>

[正式版说明](https://github.com/zhaoxinqing/tianshu-ime/releases/tag/v1.2.16) · [选择离线打字模型](#导入文字重排模型) · [SHA-256 校验值](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/SHA256SUMS.txt)

## 快速开始

### Android

Android 8.0 及以上可直接安装签名 APK。

1. 打开天枢输入法，在「快速启用」中进入系统设置启用键盘，再选择天枢输入法。
2. 在「输入测试沙盒」试打，按习惯选择九宫格双拼、九宫格全拼、14 键或 26 键全拼、双拼。
3. 需要语音时，按[离线语音指南](docs/android-m3-voice.md)准备 SenseVoice 或 Whisper 模型 ZIP，在 App 中导入并授权麦克风。

### iOS

支持 iOS 16.0 及以上版本，语音小组件需要 iOS 16.2 及以上版本。

1. 安装后，前往「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」，添加天枢键盘。
2. 点开天枢键盘并开启「允许完全访问」，让键盘与主 App 共享词库、模型和设置。在输入框中用地球键切换到天枢键盘。
3. 需要语音时，先在 App 的「语音输入」中确认麦克风和语音识别权限，以及系统离线中文语音包状态。语音包尚未就绪时，先用系统键盘听写一次。准备好后，在天枢键盘长按空格说话，松手上屏。

### 导入文字重排模型

内置离线引擎会参考前文和常用搭配，改善整句连打。想进一步调整候选排序，可以从下列三款模型中选一款。Android 与 iOS 共用同一份 ZIP。

- **[25M 精度优先](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/tianshu-msime-25m-int8-v1.zip)**（19.8 MiB）　适合经常连打整句或用前文选词，侧重上下文选词。
- **[8M 轻量版](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/tianshu-msime-8m-int8-v1.zip)**（6.5 MiB）　下载体积最小，适合看重响应速度的用户。
- **[Q4 原版](https://github.com/zhaoxinqing/tianshu-ime/releases/download/v1.2.16/tianshu-qwen3-distil-q4.zip)**（19.1 MiB）　已导入的原模型可继续使用，也可用此包切回。

导入新模型会替换当前模型。将下载的 ZIP 原样保存在设备上。Android 在 App 的「文字重排模型」中导入，iOS 在 App 的「文字智能」中导入。导入成功后，打开相应的重排开关。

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

8M 和 25M 模型基于 [chinese-ime-lm rerank-v2](https://github.com/metasequoiaime/chinese-ime-lm/releases/tag/rerank-v2) 转换。模型来源、语料署名和许可见 ZIP 中的 manifest.json。内置搭配表的训练来源与重建方式见[词库说明](shared-assets/dict_src/README.md#offline-typing-model)。

欢迎通过 [GitHub Issues](https://github.com/zhaoxinqing/tianshu-ime/issues) 反馈问题。请附上设备型号、系统版本、天枢版本和复现步骤，提交前请移除个人输入内容。
