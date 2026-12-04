# 天枢输入法 iOS 构建与离线语音

键盘在点按麦克风或长按空格时通过本地 WebKit 页面采集 16 kHz 单声道音频。页面使用非持久数据存储并阻止网络请求。Apple Speech 按当前设备可用的中文 locale 优先选取识别器，其次检查系统默认 locale。语音请求要求 `supportsOnDeviceRecognition` 和 `isAvailable`，并设置 `requiresOnDeviceRecognition = true`。

主 App 的「离线语音」区办理权限，下方输入测试框可切换到天枢键盘试用同一条语音路径。权限开启后，点按麦克风开始录音，再点「说完了」提交。长按空格可按住说话、松手提交。录音过程中显示转写预览，取消会丢弃本次录音。Apple Speech 仍生成句中标点，提交时清理结果最末的句号、问号、感叹号和省略号。旧版本的语音来源与待命偏好会被忽略，已导入文件留在 App Group。

从 build 126 更新时继续使用原 App、键盘和 widget 的 Bundle ID 及 App Group。widget 仅保留扩展身份，包内没有待命界面和后台录音入口。GitHub Actions 对这三个组件预签名并解包验证签名、标识和 App Group。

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
