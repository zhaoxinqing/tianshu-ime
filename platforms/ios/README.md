# 天枢输入法 iOS 构建与离线语音

iOS 自定义键盘扩展无麦克风权限。build 129 由用户在天枢主 App 前台开启最长 3 分钟的会话，切回输入框后由主 App 保持音频会话，iOS 会显示麦克风指示。只有键盘发出有效录音请求时才把音频交给 Apple Speech，其余音频帧直接丢弃。Apple Speech 优先选取可用的中文识别器，随后检查系统默认语言，并始终设置 `requiresOnDeviceRecognition = true`。App Group 共享请求和结果，释放按键后才允许提交，结果只能取用一次。 [Apple 自定义键盘](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html) · [Apple 音频会话](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playandrecord) · [Apple 端侧识别](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)

### SideStore 真机验收

1. 用同一 SideStore 账号覆盖安装测试 IPA。在「设置 → 通用 → 键盘 → 键盘」添加或确认 Tianshu Keyboard，开启「允许完全访问」以共享本地听写结果与文字模型。
2. 打开天枢主 App，点「开启 3 分钟键盘听写」，首次按系统提示授权麦克风和语音识别。切换到备忘录的普通文本框。长按天枢键盘空格，看到「正在听写」后说话，松手后结果应直接上屏。连续做两次，确认每次只插入一次，句中标点和手输标点保留，自动句尾终止标点移除。
3. 长按说话后上滑取消。再试听写或等待结果期间切换键盘、切换 App 或输入框，确认不提交旧结果。切换到安全输入框后确认无法发起听写。点按空格应正常打字，横滑应移动光标。
4. 验证按住超过 30 秒、会话满 3 分钟、主动关闭和实际音频中断。会话关闭后麦克风指示应结束，下一次长按应提示到主 App 重新开启。再测试撤销麦克风、语音识别及关闭键盘完全访问后的提示。
5. 在已能运行端侧中文识别的 iPhone 上开启飞行模式并关闭 Wi-Fi，重新开启会话并测试两次长按听写。用 VoiceOver 点按键盘「听写」，确认「完成」「取消」「关闭会话」可操作。
6. 确认键盘工具栏没有设置键，AI 徽章仅显示状态。主 App 的「本地文字重排模型」可通过「导入文字重排模型 ZIP」选择兼容包，校验通过后显示实际模型名称。

build 128 的主 App 录完再手动插入流程已停用。build 129 使用原 App、键盘和 Widget 的 Bundle ID 与 App Group，GitHub Actions 对三个组件预签名并解包复验。 [PR #2 与 Actions 产物入口](https://github.com/zhaoxinqing/tianshu-ime/pull/2/checks)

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
