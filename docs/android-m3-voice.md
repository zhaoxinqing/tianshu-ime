# Android M3 离线语音验收

## 构建依赖和模型

- 在仓库根目录运行 `scripts/fetch_sherpa_android.sh`。脚本下载并校验 [sherpa-onnx 2.0.3 静态 ONNX Runtime AAR](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.3)。SHA-256 为 `7744a3a8f08f017d59c2d8ed8d9b700345561f5abe9f4e06dc6eaef3a0b977b4`。也可以离线放置同一文件到 `platforms/android/third-party/sherpa-onnx-2.0.3.aar`，再用脚本校验。APK 包含 `arm64-v8a` 和 `x86_64` 的 `libsherpa-onnx-jni.so`。两种 ABI 都静态链接 ONNX Runtime，上游构建配置指向 `onnxruntime-libs` 1.28.2。APK `assets/licenses/` 内含 Apache 2.0、ONNX Runtime MIT 许可及 [ONNX Runtime 构建方第三方声明](https://github.com/csukuangfj/onnxruntime/blob/8372c86e7f15ed0d8d47e1e0afc115c30db39252/ThirdPartyNotices.txt)。
- SenseVoice-Small int8 模型可用 [sherpa-onnx 上游转换件](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2)。转换件指向 [FunASR 模型许可](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)，使用和分享时保留来源、作者和模型名称。Silero VAD 可用 [上游 ONNX 模型](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx)，项目采用 [MIT 许可](https://github.com/snakers4/silero-vad/blob/master/LICENSE)。Whisper Tiny int8 可用 [上游转换件](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-tiny.tar.bz2)，Whisper 权重适用 [OpenAI MIT 许可](https://github.com/openai/whisper/blob/main/LICENSE)。模型权重由使用者准备，构建只打包引擎和许可。

### 本地 ZIP 格式

SenseVoice 包的 ZIP 根目录放 `model.int8.onnx`、`tokens.txt`、`silero_vad.onnx`。Whisper 包的根目录放 `encoder.int8.onnx`、`decoder.int8.onnx`、`tokens.txt`、`silero_vad.onnx`。例如将 Tiny 转换件的 `tiny-encoder.int8.onnx`、`tiny-decoder.int8.onnx` 和 `tiny-tokens.txt` 分别复制为前述三个通用文件名，再加 Silero。只打包表列文件。安装包不随 APK 分发，可在设备进入飞行模式之前经 USB 复制。

```sh
# 从已整理好的模型目录执行
zip -0 ../sensevoice-offline.zip model.int8.onnx tokens.txt silero_vad.onnx
# Whisper 目录执行
zip -0 ../whisper-offline.zip encoder.int8.onnx decoder.int8.onnx tokens.txt silero_vad.onnx
```

导入器逐项检查允许文件名、重复及空文件，总解压上限 900 MiB。临时目录位于应用私有 no-backup 目录。独立进程加载模型与 VAD，执行一秒静音推理，成功后才发布模型目录及切换当前模型。失败会保留原模型。只从可信来源取得模型。独立验证进程与应用使用同一个 UID，主要隔离原生自检崩溃。导入结果表示模型可加载并完成静音推理。上屏另由 VAD 过滤空白语音。设置页重建后继续显示全应用的模型操作状态。忙时需等当前操作完成后再导入、切换或移除。自检服务设有 120 秒进程看门狗。收到自检结果或超时后，应用请求验证进程退出并等待 Binder 死亡通知。若 10 秒内未确认退出，当前模型继续可用，暂存目录保留到后续恢复。恢复先取得验证文件锁，再清理中断的解压和移除目录，并修复失效活动指针。

## Android 设备步骤

1. 记录 `adb devices -l`、`adb shell getprop ro.build.version.sdk`、`adb shell getprop ro.product.cpu.abi` 与 `adb shell getconf PAGE_SIZE`。用 `./gradlew :app:assembleDebug` 生成 APK，执行 `adb install -r app/build/outputs/apk/debug/app-debug.apk`。在系统设置启用并选用米旮旯输入法。分别验证 API 30 和 API 34 或 35。两个 ABI 和实际 16 KiB 页设备分别记录。
2. 进入飞行模式。在米旮旯宿主设置通过系统文件选择器导入 SenseVoice ZIP，等待成功提示。导入第二个可信模型并切换，再移除它。导入一个故意缺文件的 ZIP 和一个用文本替换 ONNX 文件的 ZIP，核对失败提示和先前模型仍可用。观察验证进程及 IME 进程行为。测试数据使用合成内容。
3. 打开跨进程的普通 `EditText`，输入 `8146` 并点选“中国”复查 M2。点语音键拒绝权限，检查反馈和键盘文字输入。通过系统应用设置恢复麦克风权限，回到普通文本框再次触发录音。再验证系统麦克风开关关闭或输入设备占用时的行为。
4. 短按麦克风说两句话，句间停顿 1 秒，核对音量条和两次上屏。再短按一次结束，检查尾段。长按超过 220 ms，按下即开始说预先写好的合成测试句，松手后检查首字和上屏。长按后左滑取消、切换到另一输入框或密码框，或收起键盘，应停止录音并丢弃尚未交付的结果。密码及禁个性化输入不显示麦克风。
5. 用外部视频或设备记录测量松手到文字出现。至少记录每种设备的冷启动和预热后各 10 次，验收目标为松手后小于 500 ms 且句首完整。用 `adb shell dumpsys meminfo org.zacard.migalaime` 分别记录加载前、加载中、连续听写、收起键盘满 3 分钟的 PSS 和 Native Heap。自动卸载释放 ONNX 对象，进程的代码页及分配器缓存可能仍保留。
6. 用普通 `EditText`、Compose 和 WebView 复查编辑兼容性。语音与候选共享 [M2 Unicode 提交边界](android-m2-editor-acceptance.md)，包括 API 34 起的绝对折叠光标和 API 26–33 的活动组合保护。设备验证记录模型及 ZIP 哈希、权限状态、录音结果、上屏文本、时延和内存。
7. 用可调试构建复验模型进程超时。导入合成夹具时在 `VoiceValidationService` 取得验证文件锁后、进入 `SherpaEngine.load` 前对该校验线程设断点，选择仅暂停当前线程。用 `adb shell pidof org.zacard.migalaime:voice_validation` 记录 PID，等待超时，确认该 PID 已退出后检查失败提示、当前模型和暂存目录。解除断点后重新导入正常 ZIP。另在导入期间旋转设置页，并在一次中断导入后通过 `adb shell am force-stop org.zacard.migalaime` 后重开设置，核实活动模型和恢复清理。
8. 用合成 WAV 或同一测试语句验证启动即说、连续两句、相邻两句和松手瞬间的尾音。短按听写时连续说约 20 秒，分别在强切后约 400 ms 停止和等一秒静音再停止。记录切点前后的上屏文字及顺序，再验证连续说话跨过两个切点、切点后只有静音或底噪，以及低音量讲话的尾音。切点恰好落在词中间时，单独核对送入识别的样本与模型转写。已有结果正在收尾时再次按下麦克风，确认新录音启动，检查旧结果无后续写入。

录音采用 16 kHz、单声道 PCM16。推理与采集分线程。冷启动和推理等待最多缓存 300 个 800 样本帧，约 15 秒。达到容量会停止本次录音并提示。按住说话最多 25 秒，连续听写最多 10 分钟。正常停止会保留已经进入读取调用的正数尾帧，然后排空队列并调用识别收尾。取消丢弃队列。正在收尾时的新按下会取消旧结果并开始新录音。采集和推理各保留一个活动任务与一个最新待执行任务。已开始的原生加载或推理可以完成，新的待执行任务在推理线程上等待。结果经过当前会话检查后才可上屏。

连续听写保存 30 秒原始 PCM 环形缓冲，按样本位置补最多 1.2 秒前滚，取样起点受本次录音起点和上一段处理末尾约束。VAD 检出约 20 秒连续语音时强制分段。强切保留 Silero 检测状态和会话采样时钟。紧接切点的片段可能继承 Silero 的静音延时，送入识别前需在相邻两个 10 ms 窗内具备足够的交流能量和波形变化。这也适用于正常停止时不足一个 VAD 分析窗的剩余样本。通过检查后，该段保留原始样本和顺序。直接停止时不足 20 ms 的尾段会舍弃，明显衰减的尾音或以气声为主的尾段也可能被筛掉。合成低频底噪和白噪声通过宿主验证，真实设备的底噪与低音量语音需现场验收。录音和识别文本在内存中用于本次会话。

## 宿主验证范围

Robolectric 用生产 IME、真实触摸、标准 `EditText` 及注入的合成 PCM 和识别回调验证手势及生命周期。macOS 同版本引擎可另用 `sherpa-onnx-offline` 验证模型加载和 WAV 转写，用 `sherpa-onnx-vad-with-offline-asr` 配置 `--silero-vad-min-silence-duration=.55` 验证分段。这两种验证覆盖不同层次。Android 设备上的麦克风、SAF、原生 JNI 推理、交付时延和内存需按上述步骤验收。
