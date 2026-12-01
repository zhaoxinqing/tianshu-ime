# Android 本地资产与签名验收

## 启用与测试

在米旮旯宿主页依次点击「在系统设置中启用」和「选择米旮旯输入法」。返回宿主页核对启用和选用状态。测试沙盒中默认九宫格输入 `8146` 可点选「中国」，数字框及密码框分别检查面板路由。系统深浅色和触觉反馈偏好由 Android 应用，强度选项对应系统的三档触觉反馈。触感和实际持续时长由设备决定。

## 键位 JSON

用「导出当前键位 JSON」取得默认方案模板，按跨端方案规范调整。[方案规范](项目开发文档.md#33-跨端通用自定义键位-json-规范shared-assetsschemesmigala3json)

「导入键位 JSON」完整读入不超过 64 KiB 的 UTF-8 文档，使用 Rust 解码器的方案校验检查版本、重复键和合法声韵映射。成功后原子替换本地方案，同一输入会话继续用打开键盘时的方案，下次开始新输入视图时采用新方案和助记。「恢复默认键位」移除自定义方案，生效时机相同。导入失败保留最后一份有效方案。已保存文件发生损坏时使用应用内置键位，文件保留供恢复前检查。

## 用户词库 TSV

「备份用户词库 TSV」导出本机词条、拼音、频率、置顶、屏蔽和最后学习时间。文件是 `.migala-userdict.tsv` 格式的 UTF-8 文本，含个人词汇，应由用户选择保存在可信的本地位置。Android 备份在第二行写入 `# migala-sha256 <64 位小写十六进制>` 注释，摘要基于移除这一整行后保留原换行的 UTF-8 文本。Android 恢复时扫描整份文档，见到保留的 `migala-sha256` 注释就要求它只出现在第二行、格式准确且摘要匹配。声明移位、重复或校验失败均在 SQLite 合并前拒绝。共享 Rust TSV 格式仍允许此类注释。摘要用于检测文件损坏。完全删除声明后，结构有效的文档仍按兼容的无校验 v1/v2 导入，因此无法检测完整行缺失，也无法用摘要证明备份来源。

「合并用户词库备份」先读完并检查不超过 16 MiB 的 UTF-8 文件，再在 SQLite 事务里新增缺失的 `(词条, 归一化拼音)`。本机已存在的词条和全部学习状态保留，同一词语的不同拼音独立处理。相同重复词条折叠，内容矛盾的重复词条拒绝整份导入。无效文档、错误校验值和 SQLite 写入失败均保留已有词库。重新导入不会累加词频。备份期间的 SQLite 读取得到单个时点的快照。运行中的输入法在合并完成后刷新正在解码的候选，并沿用当前编辑器的提交与学习确认。

键位及词库文件操作由应用级任务串行运行。设置页重建后可查看原任务进度和结果。取消文件选择无须修改资产。文件经 Android 系统文件选择器读写，应用没有联网或存储权限。若文件提供方写入中断，检查目的文件后重新导出。应用内部当前键位和词库可继续使用。

## Release 签名

使用 JDK 17、Android Build Tools 35.0.0 与项目标准构建环境。从仓库外的私有目录提供签名属性文件，并限制文件访问权限。`MIGALA_RELEASE_SIGNING_PROPERTIES` 指向绝对路径。Gradle 接收以下字段，`storeFile` 相对属性文件目录解析，也支持绝对路径。

```properties
storeFile=release.p12
storePassword=<keystore password>
keyAlias=<key alias>
keyPassword=<key password>
```

```sh
cd platforms/android
MIGALA_RELEASE_SIGNING_PROPERTIES="$MIGALA_SIGNING_FILE" ./gradlew :app:assembleRelease
apk=app/build/outputs/apk/release/app-release.apk
"$ANDROID_HOME/build-tools/35.0.0/apksigner" verify --verbose --print-certs "$apk"
"$ANDROID_HOME/build-tools/35.0.0/zipalign" -c -P 16 -v 4 "$apk"
"$ANDROID_HOME/build-tools/35.0.0/aapt" dump permissions "$apk"
shasum -a 256 "$apk"
```

未配置签名时 Gradle 生成 `app-release-unsigned.apk`。正式发布需长期签名身份，并记录以后可继续使用的签名证书和单调递增的 `versionCode`。隔离测试签名只验证 Release 打包链路。Android 同包名升级要求签名兼容，测试签名的 Release 无法覆盖已安装的 Debug 或其他签名版本。使用有相容签名的两次构建验证升级。切换到不同签名需先备份用户资产，在测试设备卸载旧应用、安装新包并手动恢复。卸载会清除应用的私有设置、词库、键位及模型。

## 设备验证步骤

1. 在授权设备记下 Android API、ABI、`getconf PAGE_SIZE` 和 APK SHA-256。安装并按启用向导切换，在沙盒与普通第三方编辑器验证中文、数字、密码及焦点切换。核对深浅色与触感。
2. 飞行模式下导出默认方案，改名并交换两个韵母键整行，导入后重新打开键盘验证助记和新编码。随后导入截断 JSON、重复规则和坏版本，核对之前方案仍有效。恢复默认后验证原编码。
3. 用合成内容学习词条，导出 TSV，重复合并，并尝试篡改或截断带校验备份。观察错误后原词库、频率、置顶和屏蔽仍有效。用包含本机已有和新词的备份验证合并，在设置页重建、导入时输入、导入期间切换焦点后再次检查。
4. 用相容证书的旧包和新包验证 `adb install -r`，检查词库、键位及模型。若只能换签名全新安装，记录先备份后恢复的结果。
5. 按 M3 步骤验收真实麦克风、模型文件选择、验证进程退出、JNI 推理、跨应用上屏、时延与内存。[离线语音设备验收](android-m3-voice.md)
