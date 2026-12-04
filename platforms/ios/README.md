# 天枢输入法 iOS 构建与离线语音

iOS 自定义键盘扩展无麦克风权限。build 128 起，天枢主 App 前台录音。Apple Speech 优先选择可用的中文识别器，其次检查系统默认语言。每次识别都检查 `supportsOnDeviceRecognition` 和 `isAvailable`，并要求 `requiresOnDeviceRecognition = true`。系统中断录音时取消本次听写，录音启动错误会显示系统错误域与代码。 [Apple 自定义键盘](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html) · [Apple 端侧识别](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)

### SideStore 真机验收

1. 用同一 SideStore 账号覆盖安装测试 IPA。在「设置 → 通用 → 键盘 → 键盘」添加或确认 Tianshu Keyboard，开启「允许完全访问」以共享本地听写结果与文字模型。
2. 在备忘录的普通文本框切换至天枢键盘。确认工具栏没有设置键，AI 徽章仅显示文字重排状态，其他可见工具栏按键可用。空格点按输入，横滑移动光标。点击听写键查看指引。
3. 手动打开天枢主 App，点「开始听写」并按系统提示分别授权麦克风和语音识别。说一句含句中停顿的话，点「完成听写」。主 App 显示最终文本，去除自动句尾终止标点，保留句中标点。再次录音并点「取消本次听写」，或录音中切走，确认本次内容没有生成新结果，麦克风指示结束。
4. 切回原文本框。点天枢键盘麦克风图标查看结果，再点「插入结果」。切回输入框本身不会自动输入，重复打开听写应显示指引。打开预览后切换到另一文本框，确认需在新文本框重新打开预览才可插入。手动输入的标点照常保留。
5. 分别撤销麦克风与语音识别权限，检查提示和权限设置入口。关掉键盘「允许完全访问」应显示共享条件。需要直接在文本框听写时，可切换到苹果键盘使用系统听写。
6. 在预先能运行端侧中文识别的 iPhone 上打开飞行模式并关闭 Wi-Fi，重做主 App 录音与键盘插入。用真实音频中断验证提示和麦克风释放。打开 VoiceOver 检查「听写」「插入结果」可操作，AI 状态按静态文本朗读。

听写结果只保存在本机 App Group，供手动插入或丢弃，10 分钟后不可用。取消本次录音会丢弃本次转写。更新使用原 App、键盘和 Widget 的 Bundle ID 与 App Group，GitHub Actions 对三个组件预签名并解包复验。 [PR #2 与 Actions 产物入口](https://github.com/zhaoxinqing/tianshu-ime/pull/2/checks)

## 本地测试

```sh
# 1. 编译宿主静态库并准备共享词典与键位资源
./scripts/build_ios_xcframework.sh --host-only

# 2. 运行 SwiftPM 全量单测与真引擎验证套件（直连真实 sys_dict.bin 与 Rust 内核）
cd platforms/ios
swift test -Xlinker -L../../target/release -Xlinker -lmigala_ffi
swift run -Xlinker -L../../target/release -Xlinker -lmigala_ffi MigalaVerify

# 3. 执行 iOS 零联网源码与隐私清单审计
cd ../..
python3 scripts/verify_ios_zero_network.py
```

### 真机与模拟器构建

```sh
# 1. 构建真机 + Apple Silicon 模拟器的 MigalaFFI.xcframework
./scripts/build_ios_xcframework.sh --ios-required

# 2. 打开工程并配置本机签名与 App Group
open platforms/ios/MigalaIME.xcodeproj
```
