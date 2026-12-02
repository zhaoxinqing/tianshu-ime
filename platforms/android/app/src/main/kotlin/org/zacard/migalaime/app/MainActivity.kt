package org.zacard.migalaime.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.database.ContentObserver
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.WindowInsets
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import org.zacard.migalaime.spi.ChineseInputMode
import java.io.File
import kotlin.math.roundToInt

class MainActivity : Activity() {
    private lateinit var keyboardPreferences: ImePreferences
    private lateinit var inputMethods: InputMethodManager
    private lateinit var enabledStatus: TextView
    private lateinit var selectedStatus: TextView
    private lateinit var chooseInputMethod: Button
    private lateinit var modeButton: Button
    private lateinit var localAssetStatus: TextView
    private val localAssetButtons = mutableListOf<Button>()
    private val localAssets by lazy { LocalAssetOperations.get(this) }
    private val assetObserver: () -> Unit = ::refreshLocalAssets
    private lateinit var voiceModelStatus: TextView
    private val modelOperations by lazy { VoiceModelOperations.get(applicationContext) }
    private val modelObserver: () -> Unit = ::refreshVoiceModel
    private lateinit var textRerankerStatus: TextView
    private lateinit var textRerankerToggle: Switch
    private lateinit var textRerankerImportButton: Button
    private lateinit var textRerankerRemoveButton: Button
    private val textRerankerOps by lazy { TextRerankerOperations.get(applicationContext) }
    private val textRerankerObserver: () -> Unit = ::refreshTextReranker
    private val component by lazy { ComponentName(this, MigalaInputMethodService::class.java) }
    private var launchedPicker = false
    private val settingsObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) = refreshStatus()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        keyboardPreferences = ImePreferences(this)
        inputMethods = getSystemService(InputMethodManager::class.java)
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(24), dp(20), dp(28))
            isFocusableInTouchMode = true
        }
        content.addView(text(getString(R.string.app_name), 30f, true))
        content.addView(section("启用向导"))
        enabledStatus = text("", 16f)
        selectedStatus = text("", 16f)
        content.addView(enabledStatus)
        content.addView(Button(this).apply {
            text = "1. 在系统设置中启用"
            setOnClickListener { startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) }
        })
        content.addView(selectedStatus)
        chooseInputMethod = Button(this).apply {
            text = "2. 选择米旮旯输入法"
            setOnClickListener { inputMethods.showInputMethodPicker() }
        }
        content.addView(chooseInputMethod)
        content.addView(section("3. 输入法测试沙盒"))
        content.addView(text("支持九宫格米旮旯3双拼（8146→中国）、九宫格全拼（94664486→中国）与 26 键全拼（zhongguo→中国）。", 15f))
        content.addView(field("普通文本", InputType.TYPE_CLASS_TEXT, EditorInfo.IME_ACTION_SEARCH))
        content.addView(field("数字", InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL, EditorInfo.IME_ACTION_NEXT))
        content.addView(field("密码", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, EditorInfo.IME_ACTION_DONE))

        content.addView(section("中文输入方式"))
        modeButton = Button(this).apply {
            text = currentModeLabel()
            setOnClickListener {
                val modes = ChineseInputMode.entries
                val current = keyboardPreferences.settings().chineseMode.ordinal
                AlertDialog.Builder(this@MainActivity).setTitle("选择中文输入方式")
                    .setSingleChoiceItems(modes.map { it.displayName }.toTypedArray(), current) { dialog, choice ->
                        keyboardPreferences.setChineseMode(modes[choice])
                        text = currentModeLabel()
                        dialog.dismiss()
                    }.setNegativeButton("取消", null).show()
            }
        }
        content.addView(modeButton)

        content.addView(section("键盘设置"))
        val settings = keyboardPreferences.settings()
        content.addView(toggle("按键声韵助记", ImePreferences.ShowKeyHints, settings.showKeyHints))
        content.addView(toggle("按键震动", ImePreferences.Haptics, settings.haptics))
        addSlider(content, "系统触觉强度", ImePreferences.HapticStrength, 1, 3, settings.hapticStrength) {
            listOf("轻", "中", "强")[it - 1]
        }
        addSlider(content, "按键震动时长", ImePreferences.HapticDuration, 0, 50, settings.hapticDurationMillis) {
            if (it == 0) "跟随系统触觉" else "$it ms"
        }
        addSlider(content, "键盘高度", ImePreferences.HeightPercent, 75, 130, settings.heightPercent) { "$it%" }

        content.addView(section("键位与词库"))
        localAssetStatus = text("正在读取键位状态", 16f)
        content.addView(localAssetStatus)
        addAssetButton(content, "导入键位 JSON") { pickLocalAsset(LocalAssetOperations.Action.ImportScheme) }
        addAssetButton(content, "导出当前键位 JSON") { pickLocalAsset(LocalAssetOperations.Action.ExportScheme) }
        addAssetButton(content, "恢复默认键位") {
            AlertDialog.Builder(this).setTitle("恢复米旮旯3默认键位？")
                .setMessage("将移除当前自定义方案，下次打开键盘时生效。")
                .setPositiveButton("恢复") { _, _ -> if (!localAssets.resetScheme()) assetBusy() }
                .setNegativeButton("取消", null).show()
        }
        addAssetButton(content, "备份用户词库 TSV") { pickLocalAsset(LocalAssetOperations.Action.ExportDictionary) }
        addAssetButton(content, "合并用户词库备份") {
            AlertDialog.Builder(this).setTitle("合并本地用户词库？")
                .setMessage("添加备份中的新词条。本机已有的词频、置顶和屏蔽设置保留。")
                .setPositiveButton("选择备份") { _, _ -> pickLocalAsset(LocalAssetOperations.Action.ImportDictionary) }
                .setNegativeButton("取消", null).show()
        }

        content.addView(section("本地文字重排模型（离线语义消歧）"))
        textRerankerStatus = text("", 16f)
        content.addView(textRerankerStatus)
        textRerankerToggle = Switch(this).apply {
            text = "启用神经重排"
            minHeight = dp(48)
            isChecked = settings.neuralRerankEnabled
            setOnCheckedChangeListener { _, checked ->
                keyboardPreferences.preferences.edit().putBoolean(ImePreferences.NeuralRerank, checked).apply()
                refreshTextReranker()
            }
        }
        content.addView(textRerankerToggle)
        textRerankerImportButton = Button(this).apply {
            text = "从本地导入文字模型 (.zip)"
            setOnClickListener {
                if (textRerankerOps.busy) return@setOnClickListener
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                    putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"))
                    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                }
                try {
                    startActivityForResult(intent, 3)
                } catch (_: ActivityNotFoundException) {
                    Toast.makeText(this@MainActivity, "此设备没有可用的系统文件选择器", Toast.LENGTH_SHORT).show()
                }
            }
        }
        content.addView(textRerankerImportButton)
        textRerankerRemoveButton = Button(this).apply {
            text = "移除模型释放空间"
            setOnClickListener {
                if (textRerankerOps.busy) return@setOnClickListener
                val active = textRerankerOps.models.active()
                if (active == null) {
                    Toast.makeText(this@MainActivity, "当前未导入本地文字重排模型", Toast.LENGTH_SHORT).show()
                    return@setOnClickListener
                }
                AlertDialog.Builder(this@MainActivity).setTitle("移除文字重排模型？")
                    .setMessage("将删除「${active.name}」并释放约 ${formatSizeMb(active.sizeBytes)} MB 空间，输入法会自动回退到内置 N-gram 引擎。")
                    .setPositiveButton("移除") { _, _ -> textRerankerOps.removeActive() }
                    .setNegativeButton("取消", null).show()
            }
        }
        content.addView(textRerankerRemoveButton)
        refreshTextReranker()

        content.addView(section("离线语音"))
        voiceModelStatus = text("", 16f)
        content.addView(voiceModelStatus)
        content.addView(Button(this).apply {
            text = "导入本地语音模型 ZIP"
            setOnClickListener {
                if (modelOperations.busy) return@setOnClickListener
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                    putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"))
                    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                }
                try {
                    startActivityForResult(intent, 2)
                } catch (_: ActivityNotFoundException) {
                    Toast.makeText(this@MainActivity, "此设备没有可用的系统文件选择器", Toast.LENGTH_SHORT).show()
                }
            }
        })
        content.addView(Button(this).apply {
            text = "切换或移除语音模型"
            setOnClickListener { if (!modelOperations.busy) manageVoiceModels() }
        })
        refreshVoiceModel()
        content.addView(section("隐私"))
        content.addView(text("米旮旯没有联网权限。键位和学习记录保存在本机，备份由你选择保存位置。只有主动使用离线语音时才申请麦克风权限，密码框停用中文与语音，禁个性化输入框可正常输入中文且不写入学习记录。", 15f))
        setContentView(ScrollView(this).apply {
            isFillViewport = true
            addView(content)
            if (Build.VERSION.SDK_INT >= 30) {
                setOnApplyWindowInsetsListener { view, windowInsets ->
                    val bars = windowInsets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                    view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                    windowInsets
                }
            }
        })
    }

    private fun currentModeLabel() = "当前模式 · ${keyboardPreferences.settings().chineseMode.displayName}"

    override fun onStart() {
        super.onStart()
        listOf(Settings.Secure.ENABLED_INPUT_METHODS, Settings.Secure.DEFAULT_INPUT_METHOD).forEach {
            contentResolver.registerContentObserver(Settings.Secure.getUriFor(it), false, settingsObserver)
        }
        refreshStatus()
        if (modelOperations.outcome == null && !modelOperations.busy) modelOperations.recover()
        modelOperations.observe(modelObserver)
        if (textRerankerOps.outcome == null && !textRerankerOps.busy) textRerankerOps.recover()
        textRerankerOps.observe(textRerankerObserver)
        localAssets.observe(assetObserver)
        localAssets.loadStatus()
    }

    override fun onResume() {
        super.onResume()
        // P1-5: Recover if a previous SAF picker exited abnormally without delivering onActivityResult.
        if (!launchedPicker) localAssets.clearStalePicker()
        launchedPicker = false
        modeButton.text = currentModeLabel()
        refreshStatus()
        refreshTextReranker()
    }

    override fun onStop() {
        modelOperations.removeObserver(modelObserver)
        textRerankerOps.removeObserver(textRerankerObserver)
        localAssets.removeObserver(assetObserver)
        contentResolver.unregisterContentObserver(settingsObserver)
        super.onStop()
    }

    @Deprecated("Uses the platform SAF activity result")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        launchedPicker = false
        val uri = if (resultCode == RESULT_OK) data?.data else null
        when (requestCode) {
            2 -> uri?.let(::importVoiceModel)
            3 -> uri?.let(::importTextReranker)
            else -> LocalAssetOperations.Action.entries.find { it.request == requestCode }?.let {
                if (!localAssets.completePicker(it, uri)) assetBusy()
            }
        }
    }

    private fun addAssetButton(content: LinearLayout, label: String, click: () -> Unit) {
        val button = Button(this).apply { text = label; setOnClickListener { click() } }
        localAssetButtons.add(button)
        content.addView(button)
    }

    private fun pickLocalAsset(action: LocalAssetOperations.Action) {
        if (!localAssets.beginPicker(action)) return assetBusy()
        val intent = Intent(if (action.filename == null) Intent.ACTION_OPEN_DOCUMENT else Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = action.mime
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            action.filename?.let { putExtra(Intent.EXTRA_TITLE, it) }
        }
        try {
            launchedPicker = true
            startActivityForResult(intent, action.request)
        } catch (_: ActivityNotFoundException) {
            launchedPicker = false
            localAssets.completePicker(action, null)
            Toast.makeText(this, "此设备没有可用的系统文件选择器", Toast.LENGTH_SHORT).show()
        }
    }

    private fun assetBusy() = Toast.makeText(this, "正在处理本地文件，完成后可重试", Toast.LENGTH_SHORT).show()

    private fun refreshLocalAssets() {
        localAssetButtons.forEach { it.isEnabled = !localAssets.busy }
        localAssetStatus.text = if (localAssets.busy) "正在处理本地文件" else listOfNotNull(
            localAssets.schemeName?.let { "当前键位 · $it" } ?: "当前键位状态待读取", localAssets.message,
        ).joinToString("\n")
    }

    private fun importVoiceModel(uri: Uri) {
        if (!VoiceModelOperations.importFrom(applicationContext, uri)) {
            Toast.makeText(this, "正在处理语音模型，请完成后重试", Toast.LENGTH_SHORT).show()
        }
    }

    private fun importTextReranker(uri: Uri) {
        if (!textRerankerOps.importFrom(applicationContext, uri)) {
            Toast.makeText(this, "正在处理文字重排模型，请完成后重试", Toast.LENGTH_SHORT).show()
        }
    }

    private fun refreshTextReranker() {
        val active = textRerankerOps.models.active()
        val enabled = keyboardPreferences.settings().neuralRerankEnabled
        textRerankerImportButton.isEnabled = !textRerankerOps.busy
        textRerankerRemoveButton.isEnabled = !textRerankerOps.busy && active != null
        textRerankerToggle.isEnabled = !textRerankerOps.busy
        val summary = when {
            active == null -> "未导入 — 当前使用内置 N-gram 引擎"
            enabled -> "已启用：${active.name} (${formatSizeMb(active.sizeBytes)} MB)"
            else -> "已停用：${active.name} (${formatSizeMb(active.sizeBytes)} MB) — 当前使用内置 N-gram 引擎"
        }
        textRerankerStatus.text = when {
            textRerankerOps.busy -> "正在导入并自检文字重排模型…"
            else -> listOfNotNull(summary, textRerankerOps.outcome?.message).joinToString("\n")
        }
    }

    private fun formatSizeMb(bytes: Long): String {
        val mb = bytes / (1024.0 * 1024.0)
        return String.format(java.util.Locale.US, "%.1f", mb)
    }

    private fun refreshVoiceModel() {
        val active = modelOperations.models.active()?.let {
            "当前模型 · ${it.family} · ${it.id.take(8)} (${directorySizeMb(it.directory)} MB)"
        } ?: "尚未导入语音模型"
        voiceModelStatus.text = when {
            modelOperations.busy -> "正在处理语音模型"
            else -> listOfNotNull(active, modelOperations.outcome?.message).joinToString("\n")
        }
    }

    private fun manageVoiceModels() {
        val models = modelOperations.models.available()
        if (models.isEmpty()) {
            Toast.makeText(this, R.string.voice_model_required, Toast.LENGTH_SHORT).show()
            return
        }
        val activeId = modelOperations.models.active()?.id
        val labels = models.map { model ->
            val tag = if (model.id == activeId) " [当前]" else ""
            "${model.family} · ${model.id.take(8)} (${directorySizeMb(model.directory)} MB)$tag"
        }.toTypedArray()
        AlertDialog.Builder(this).setTitle("选择模型")
            .setItems(labels) { _, index ->
                val model = models[index]
                AlertDialog.Builder(this).setTitle(model.family)
                    .setPositiveButton("启用") { _, _ ->
                        modelOperations.submit("已启用模型", "无法启用模型") { it.activate(model.id) }
                    }
                    .setNeutralButton("移除") { _, _ ->
                        modelOperations.submit("已移除模型", "无法移除模型") { it.remove(model.id) }
                    }
                    .setNegativeButton("取消", null).show()
            }.setNegativeButton("取消", null).show()
    }

    private fun directorySizeMb(dir: File): Long =
        dir.walkTopDown().filter { it.isFile }.sumOf { it.length() } / (1024 * 1024)

    private fun refreshStatus() {
        val enabled = inputMethods.enabledInputMethodList.any { ComponentName.unflattenFromString(it.id) == component }
        val current = Settings.Secure.getString(contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD)
        val selected = current?.let(ComponentName::unflattenFromString) == component
        enabledStatus.text = if (enabled) "系统状态 · 已启用" else "系统状态 · 未启用"
        selectedStatus.text = if (selected) "当前输入法 · 米旮旯" else "当前输入法 · 其他"
        chooseInputMethod.isEnabled = enabled
    }

    private fun text(value: String, size: Float, bold: Boolean = false) = TextView(this).apply {
        text = value
        textSize = size
        if (bold) typeface = Typeface.DEFAULT_BOLD
        gravity = Gravity.CENTER_VERTICAL
        setPadding(0, dp(4), 0, dp(4))
    }

    private fun section(value: String) = text(value, 21f, true).apply {
        setPadding(0, dp(22), 0, dp(8))
    }

    private fun toggle(label: String, key: String, initial: Boolean) = Switch(this).apply {
        text = label
        minHeight = dp(48)
        isChecked = initial
        setOnCheckedChangeListener { _, checked -> keyboardPreferences.preferences.edit().putBoolean(key, checked).apply() }
    }

    private fun addSlider(content: LinearLayout, title: String, key: String, lower: Int, upper: Int, initial: Int, format: (Int) -> String) {
        val label = text("$title · ${format(initial)}", 16f)
        content.addView(label)
        content.addView(SeekBar(this).apply {
            contentDescription = title
            max = upper - lower
            progress = initial - lower
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(seekBar: SeekBar, progress: Int, fromUser: Boolean) {
                    val value = lower + progress
                    label.text = "$title · ${format(value)}"
                    if (fromUser) keyboardPreferences.preferences.edit().putInt(key, value).apply()
                }
                override fun onStartTrackingTouch(seekBar: SeekBar) = Unit
                override fun onStopTrackingTouch(seekBar: SeekBar) = Unit
            })
        })
    }

    private fun field(label: String, type: Int, action: Int) = CheckedInsertionEditText(this).apply {
        id = android.view.View.generateViewId()
        hint = label
        setSingleLine()
        inputType = type
        imeOptions = action
        isSaveEnabled = false
    }

    private fun dp(size: Int) = (resources.displayMetrics.density * size).roundToInt()
}
