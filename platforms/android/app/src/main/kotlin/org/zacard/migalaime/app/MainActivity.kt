package org.zacard.migalaime.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.content.SharedPreferences
import android.content.res.Configuration
import android.database.ContentObserver
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.FinalHighlight
import org.zacard.migalaime.spi.DefaultQuickPhrases
import org.zacard.migalaime.spi.FuzzyFlags
import org.zacard.migalaime.spi.ImeThemePreset
import org.zacard.migalaime.spi.OneHandedMode
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import kotlin.math.roundToInt

class MainActivity : Activity() {
    private lateinit var keyboardPreferences: ImePreferences
    private lateinit var inputMethods: InputMethodManager
    private lateinit var enabledStatus: TextView
    private lateinit var selectedStatus: TextView
    private lateinit var chooseInputMethod: Button
    private lateinit var modeButton: Button
    private lateinit var shuangpinToggle: Switch
    private lateinit var wholeFinalsToggle: Switch
    private lateinit var highlightButton: Button
    private val modeListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        when (key) {
            ImePreferences.ChineseMode -> modeButton.text = currentModeLabel()
            ImePreferences.ShuangpinHints, ImePreferences.WholeFinals, ImePreferences.HighlightColor -> refreshHintControls()
        }
    }
    private lateinit var themeButton: Button
    private lateinit var oneHandedButton: Button
    private lateinit var fuzzyButton: Button
    private lateinit var quickPhraseStatus: TextView
    private lateinit var localAssetStatus: TextView
    private val localAssetButtons = mutableListOf<Button>()
    private val localAssets by lazy { LocalAssetOperations.get(this) }
    private val assetObserver: () -> Unit = ::refreshLocalAssets
    private lateinit var voiceModelStatus: TextView
    private val modelOperations by lazy { VoiceModelOperations.get(applicationContext) }
    private val modelObserver: () -> Unit = ::refreshVoiceModel
    private lateinit var textRerankerBadge: TextView
    private lateinit var textRerankerStatus: TextView
    private lateinit var textRerankerTelemetry: TextView
    private lateinit var textRerankerToggle: Switch
    private lateinit var textRerankerImportButton: Button
    private lateinit var textRerankerTestButton: Button
    private lateinit var textRerankerRemoveButton: Button
    private var textRerankerDiagResult: String? = null
    private var runningDiag = false
    private val diagExecutor = Executors.newSingleThreadExecutor { Thread(it, "Migala AI diagnostic") }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val textRerankerOps by lazy { TextRerankerOperations.get(applicationContext) }
    private val textRerankerObserver: () -> Unit = ::refreshTextReranker
    private val component by lazy { ComponentName(this, MigalaInputMethodService::class.java) }
    private var launchedPicker = false
    private val settingsObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) = refreshStatus()
    }

    private var darkMode = false
    private val pageBg get() = Color.parseColor(if (darkMode) "#121419" else "#F2F5FA")
    private val cardBg get() = Color.parseColor(if (darkMode) "#1C1F27" else "#FFFFFF")
    private val cardStroke get() = Color.parseColor(if (darkMode) "#2B303C" else "#E2E8F2")
    private val primaryText get() = Color.parseColor(if (darkMode) "#F5F7FA" else "#141820")
    private val secondaryText get() = Color.parseColor(if (darkMode) "#9FA7B6" else "#5B6475")
    private val accentColor get() = Color.parseColor(if (darkMode) "#4D9EFF" else "#1D63ED")
    private val accentSoft get() = Color.parseColor(if (darkMode) "#1D3150" else "#E7F0FF")
    private val aiColor get() = Color.parseColor(if (darkMode) "#C4B5FD" else "#6D28D9")
    private val aiSoft get() = Color.parseColor(if (darkMode) "#2D224C" else "#EDE9FE")
    private val neutralBtnBg get() = Color.parseColor(if (darkMode) "#272B36" else "#EEF2F8")
    private val dangerText get() = Color.parseColor(if (darkMode) "#F87171" else "#C81E1E")
    private val inputBg get() = Color.parseColor(if (darkMode) "#242833" else "#F6F8FC")

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        darkMode = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        keyboardPreferences = ImePreferences(this)
        inputMethods = getSystemService(InputMethodManager::class.java)

        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(20), dp(16), dp(32))
            isFocusableInTouchMode = true
        }

        // Hero header
        content.addView(text(getString(R.string.app_name), 28f, bold = true).apply {
            setTextColor(primaryText)
            setPadding(dp(4), dp(4), dp(4), dp(2))
        })
        content.addView(text("v${BuildConfig.VERSION_NAME} · 零联网权限 · 白霜现代词库 / 英文联想 / 离线 AI 重排", 13.5f).apply {
            setTextColor(secondaryText)
            setPadding(dp(4), 0, dp(4), dp(14))
        })

        // 1. Setup Card
        content.addView(card("快速启用") { card ->
            enabledStatus = text("", 14.5f)
            selectedStatus = text("", 14.5f)
            card.addView(enabledStatus)
            card.addView(selectedStatus)
            card.addView(styledButton("1. 在系统设置中启用", primary = true) {
                startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
            })
            chooseInputMethod = styledButton("2. 选择天枢输入法", primary = false) {
                inputMethods.showInputMethodPicker()
            }
            card.addView(chooseInputMethod)
        })

        // 2. Sandbox Card
        content.addView(card("输入测试沙盒") { card ->
            card.addView(text("支持九宫格和全键盘的全拼、双拼。在下方选择全键双拼方案，试试小鹤双拼 vsgo 输入「中国」。可在下方「双拼键帽助记」设置中隐藏提示。", 13.5f).apply {
                setTextColor(secondaryText)
            })
            card.addView(field("普通文本（可在此实测打字与 AI 重排）", InputType.TYPE_CLASS_TEXT, EditorInfo.IME_ACTION_SEARCH))
            card.addView(field("数字输入", InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL, EditorInfo.IME_ACTION_NEXT))
            card.addView(field("密码框（自动停用中文、AI 与学习）", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, EditorInfo.IME_ACTION_DONE))
        })

        // 3. Offline Neural Text Reranker Card (AI)
        val settings = keyboardPreferences.settings()
        content.addView(card(getString(R.string.text_reranker_model_title)) { card ->
            textRerankerBadge = TextView(this).apply {
                textSize = 12f
                typeface = Typeface.DEFAULT_BOLD
                setPadding(dp(10), dp(4), dp(10), dp(4))
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) }
            }
            card.addView(textRerankerBadge)
            textRerankerStatus = text("", 14.5f)
            card.addView(textRerankerStatus)
            card.addView(text(getString(R.string.text_reranker_import_format), 13f).apply {
                setTextColor(secondaryText)
            })
            textRerankerTelemetry = text("", 13f).apply { setTextColor(secondaryText) }
            card.addView(textRerankerTelemetry)
            textRerankerToggle = Switch(this).apply {
                text = "启用神经重排"
                textSize = 15f
                setTextColor(primaryText)
                minHeight = dp(46)
                isChecked = settings.neuralRerankEnabled
                setOnCheckedChangeListener { _, checked ->
                    keyboardPreferences.preferences.edit().putBoolean(ImePreferences.NeuralRerank, checked).apply()
                    refreshTextReranker()
                }
            }
            card.addView(textRerankerToggle)
            textRerankerImportButton = styledButton(getString(R.string.text_reranker_import_zip), primary = true) {
                if (textRerankerOps.busy) return@styledButton
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                    putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"))
                    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                }
                try {
                    startActivityForResult(intent, 3)
                } catch (_: ActivityNotFoundException) {
                    Toast.makeText(this@MainActivity, R.string.model_import_picker_unavailable, Toast.LENGTH_SHORT).show()
                }
            }
            card.addView(textRerankerImportButton)
            textRerankerTestButton = styledButton("立即实测 AI 语义消歧", primary = false) {
                runAiDiagnostic()
            }
            card.addView(textRerankerTestButton)
            textRerankerRemoveButton = styledButton("移除模型释放空间", primary = false, danger = true) {
                if (textRerankerOps.busy) return@styledButton
                val active = textRerankerOps.models.active()
                if (active == null) {
                    Toast.makeText(this@MainActivity, "当前未导入本地文字重排模型", Toast.LENGTH_SHORT).show()
                    return@styledButton
                }
                AlertDialog.Builder(this@MainActivity).setTitle("移除文字重排模型？")
                    .setMessage("将删除「${active.name}」并释放约 ${formatSizeMb(active.sizeBytes)} MB 空间，输入法会自动回退到内置 N-gram 引擎。")
                    .setPositiveButton("移除") { _, _ ->
                        textRerankerDiagResult = null
                        textRerankerOps.removeActive()
                    }
                    .setNegativeButton("取消", null).show()
            }
            card.addView(textRerankerRemoveButton)
        })
        refreshTextReranker()

        // 4. Input Mode & Keyboard Preferences Card
        content.addView(card("中文输入方式与手感") { card ->
            modeButton = styledButton(currentModeLabel(), primary = false) {
                val modes = ChineseInputMode.entries
                val current = keyboardPreferences.settings().chineseMode.ordinal
                AlertDialog.Builder(this@MainActivity).setTitle("选择中文输入方式")
                    .setSingleChoiceItems(modes.map { it.displayName }.toTypedArray(), current) { dialog, choice ->
                        keyboardPreferences.setChineseMode(modes[choice])
                        modeButton.text = currentModeLabel()
                        dialog.dismiss()
                    }.setNegativeButton("取消", null).show()
            }
            card.addView(modeButton)
            card.addView(text("14键：轻点输入整组，左右滑动选对应字母，点左侧拼音锁定读音。", 13f))
            themeButton = styledButton(currentThemeLabel(), primary = false) {
                val themes = ImeThemePreset.entries
                val current = keyboardPreferences.settings().themePreset.ordinal
                AlertDialog.Builder(this@MainActivity).setTitle("选择键盘主题皮肤")
                    .setSingleChoiceItems(themes.map { it.displayName }.toTypedArray(), current) { dialog, choice ->
                        keyboardPreferences.setThemePreset(themes[choice])
                        themeButton.text = currentThemeLabel()
                        dialog.dismiss()
                    }.setNegativeButton("取消", null).show()
            }
            card.addView(themeButton)
            oneHandedButton = styledButton(currentOneHandedLabel(), primary = false) {
                val modes = OneHandedMode.entries
                val current = keyboardPreferences.settings().oneHanded.ordinal
                AlertDialog.Builder(this@MainActivity).setTitle("选择单手模式")
                    .setSingleChoiceItems(modes.map { it.displayName }.toTypedArray(), current) { dialog, choice ->
                        keyboardPreferences.setOneHanded(modes[choice])
                        oneHandedButton.text = currentOneHandedLabel()
                        dialog.dismiss()
                    }.setNegativeButton("取消", null).show()
            }
            card.addView(oneHandedButton)
            fuzzyButton = styledButton(currentFuzzyLabel(), primary = false) {
                showFuzzyDialog()
            }
            card.addView(fuzzyButton)
            card.addView(toggle("自动联想词", ImePreferences.NextWordPrediction, settings.nextWordPredictionEnabled))
            shuangpinToggle = toggle("双拼键帽助记（14 / 26 键）", ImePreferences.ShuangpinHints, settings.shuangpinHints)
            card.addView(shuangpinToggle)
            wholeFinalsToggle = toggle("整键韵母", ImePreferences.WholeFinals, settings.wholeFinals)
            card.addView(wholeFinalsToggle)
            highlightButton = styledButton("韵母高亮颜色", primary = false) { chooseHighlight() }
            card.addView(highlightButton)
            refreshHintControls()
            card.addView(toggle("九宫格与符号助记", ImePreferences.ShowKeyHints, settings.showKeyHints))
            card.addView(toggle("按键震动", ImePreferences.Haptics, settings.haptics))
            addSlider(card, "系统触觉强度", ImePreferences.HapticStrength, 1, 3, settings.hapticStrength) {
                listOf("轻", "中", "强")[it - 1]
            }
            addSlider(card, "按键震动时长", ImePreferences.HapticDuration, 0, 50, settings.hapticDurationMillis) {
                if (it == 0) "跟随系统触觉" else "$it ms"
            }
            addSlider(card, "键盘高度", ImePreferences.HeightPercent, 75, 130, settings.heightPercent) { "$it%" }
        })

        // 4b. Quick Phrases Card
        content.addView(card("常用短语（键盘顶栏一键发送）") { card ->
            quickPhraseStatus = text(currentPhraseSummary(), 14f).apply { setTextColor(secondaryText) }
            card.addView(quickPhraseStatus)
            card.addView(styledButton("添加常用短语", primary = false) { showAddPhraseDialog() })
            card.addView(styledButton("管理或删除常用短语", primary = false) { showManagePhrasesDialog() })
            card.addView(styledButton("恢复默认常用短语", primary = false) {
                keyboardPreferences.setQuickPhrases(DefaultQuickPhrases)
                quickPhraseStatus.text = currentPhraseSummary()
            })
        })

        // 5. Scheme & User Dictionary Card
        content.addView(card("键位与词库") { card ->
            localAssetStatus = text("正在读取键位状态", 14.5f)
            card.addView(localAssetStatus)
            addAssetButton(card, "导入键位 JSON") { pickLocalAsset(LocalAssetOperations.Action.ImportScheme) }
            addAssetButton(card, "导出当前键位 JSON") { pickLocalAsset(LocalAssetOperations.Action.ExportScheme) }
            addAssetButton(card, "恢复默认键位") {
                AlertDialog.Builder(this).setTitle("恢复天枢默认双拼键位？")
                    .setMessage("将移除当前自定义方案，下次打开键盘时生效。")
                    .setPositiveButton("恢复") { _, _ -> if (!localAssets.resetScheme()) assetBusy() }
                    .setNegativeButton("取消", null).show()
            }
            addAssetButton(card, "备份用户词库 TSV") { pickLocalAsset(LocalAssetOperations.Action.ExportDictionary) }
            addAssetButton(card, "合并用户词库备份") {
                AlertDialog.Builder(this).setTitle("合并本地用户词库？")
                    .setMessage("添加备份中的新词条。本机已有的词频、置顶和屏蔽设置保留。")
                    .setPositiveButton("选择备份") { _, _ -> pickLocalAsset(LocalAssetOperations.Action.ImportDictionary) }
                    .setNegativeButton("取消", null).show()
            }
        })

        // 6. Offline Voice Card
        content.addView(card(getString(R.string.voice_model_title)) { card ->
            voiceModelStatus = text("", 14.5f)
            card.addView(voiceModelStatus)
            card.addView(text(getString(R.string.voice_model_import_format), 13f).apply {
                setTextColor(secondaryText)
            })
            card.addView(styledButton(getString(R.string.voice_model_import_zip), primary = false) {
                if (modelOperations.busy) return@styledButton
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                    putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"))
                    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                }
                try {
                    startActivityForResult(intent, 2)
                } catch (_: ActivityNotFoundException) {
                    Toast.makeText(this@MainActivity, R.string.model_import_picker_unavailable, Toast.LENGTH_SHORT).show()
                }
            })
            card.addView(styledButton("切换或移除语音模型", primary = false) {
                if (!modelOperations.busy) manageVoiceModels()
            })
        })
        refreshVoiceModel()

        // 7. Privacy Card
        content.addView(card("隐私声明") { card ->
            card.addView(text("天枢输入法彻底移除了联网权限。键位、词库学习与离线 AI 重排全部在本机完成，不上传任何按键或文本。仅主动触发离线语音时才申请麦克风权限；密码框自动停用中文、AI 与语音。", 13.5f).apply {
                setTextColor(secondaryText)
            })
        })

        setContentView(ScrollView(this).apply {
            isFillViewport = true
            setBackgroundColor(pageBg)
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

    private fun runAiDiagnostic() {
        val active = textRerankerOps.models.active()
        if (active == null) {
            Toast.makeText(this, R.string.text_reranker_model_required, Toast.LENGTH_SHORT).show()
            return
        }
        if (runningDiag) return
        runningDiag = true
        textRerankerDiagResult = "正在执行实时端侧推理测试…"
        refreshTextReranker()
        diagExecutor.execute {
            val report = runCatching {
                val res = NeuralRerankerSession.runDiagnostic(active)
                val status = if (res.passed) "✓ AI 语义重排实测生效" else "⚠ 实测未达预期"
                String.format(
                    Locale.US,
                    "%s · 6 候选耗时 %.1f ms\n「今天去医院」→ %s (优势 %+.2f)  |  「参加下午的」→ %s (优势 %+.2f)",
                    status,
                    res.latencyMs,
                    res.hospitalWinner,
                    res.hospitalMargin,
                    res.meetingWinner,
                    res.meetingMargin,
                )
            }.getOrElse { "✗ 推理测试失败：${it.message ?: "模型文件异常"}" }
            mainHandler.post {
                runningDiag = false
                textRerankerDiagResult = report
                refreshTextReranker()
            }
        }
    }

    private fun currentModeLabel() = "当前模式 · ${keyboardPreferences.settings().chineseMode.displayName}"
    private fun currentThemeLabel() = "键盘主题 · ${keyboardPreferences.settings().themePreset.displayName}"
    private fun currentOneHandedLabel() = "单手模式 · ${keyboardPreferences.settings().oneHanded.displayName}"
    private fun currentFuzzyLabel(): String {
        val flags = keyboardPreferences.settings().fuzzyFlags
        val count = FuzzyFlags.options.count { (bit, _) -> (flags and bit) != 0 }
        return if (count == 0) "模糊音设置 · 未开启" else "模糊音设置 · 已开启 $count 项"
    }
    private fun currentPhraseSummary(): String {
        val list = keyboardPreferences.settings().quickPhrases
        return "已配置 ${list.size} 条快捷短语，可在键盘顶栏气泡图标中一键上屏。"
    }

    private fun showFuzzyDialog() {
        var workingFlags = keyboardPreferences.settings().fuzzyFlags
        val labels = FuzzyFlags.options.map { it.second }.toTypedArray()
        val checked = BooleanArray(FuzzyFlags.options.size) { idx ->
            (workingFlags and FuzzyFlags.options[idx].first) != 0
        }
        AlertDialog.Builder(this).setTitle("模糊音设置（三模式通用）")
            .setMultiChoiceItems(labels, checked) { _, index, isChecked ->
                val bit = FuzzyFlags.options[index].first
                workingFlags = if (isChecked) workingFlags or bit else workingFlags and bit.inv()
            }
            .setPositiveButton("保存") { _, _ ->
                keyboardPreferences.setFuzzyFlags(workingFlags)
                fuzzyButton.text = currentFuzzyLabel()
            }
            .setNeutralButton("全关") { _, _ ->
                keyboardPreferences.setFuzzyFlags(0)
                fuzzyButton.text = currentFuzzyLabel()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun showAddPhraseDialog() {
        val input = EditText(this).apply {
            hint = "输入常用邮箱、地址或回复短语"
            setPadding(dp(16), dp(12), dp(16), dp(12))
        }
        AlertDialog.Builder(this).setTitle("添加常用短语")
            .setView(input)
            .setPositiveButton("添加") { _, _ ->
                val v = input.text?.toString()?.trim().orEmpty()
                if (v.isNotEmpty()) {
                    val updated = listOf(v) + keyboardPreferences.settings().quickPhrases.filterNot { it == v }
                    keyboardPreferences.setQuickPhrases(updated)
                    quickPhraseStatus.text = currentPhraseSummary()
                }
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun showManagePhrasesDialog() {
        val current = keyboardPreferences.settings().quickPhrases
        if (current.isEmpty()) return
        AlertDialog.Builder(this).setTitle("点击短语可将其删除")
            .setItems(current.toTypedArray()) { _, index ->
                val next = current.filterIndexed { i, _ -> i != index }
                keyboardPreferences.setQuickPhrases(if (next.isEmpty()) DefaultQuickPhrases else next)
                quickPhraseStatus.text = currentPhraseSummary()
            }
            .setNegativeButton("关闭", null)
            .show()
    }

    override fun onStart() {
        super.onStart()
        keyboardPreferences.preferences.registerOnSharedPreferenceChangeListener(modeListener)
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
        if (!launchedPicker) localAssets.clearStalePicker()
        launchedPicker = false
        modeButton.text = currentModeLabel()
        refreshHintControls()
        themeButton.text = currentThemeLabel()
        oneHandedButton.text = currentOneHandedLabel()
        fuzzyButton.text = currentFuzzyLabel()
        quickPhraseStatus.text = currentPhraseSummary()
        refreshStatus()
        refreshTextReranker()
    }

    override fun onStop() {
        keyboardPreferences.preferences.unregisterOnSharedPreferenceChangeListener(modeListener)
        modelOperations.removeObserver(modelObserver)
        textRerankerOps.removeObserver(textRerankerObserver)
        localAssets.removeObserver(assetObserver)
        contentResolver.unregisterContentObserver(settingsObserver)
        super.onStop()
    }

    override fun onDestroy() {
        diagExecutor.shutdownNow()
        super.onDestroy()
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
        val button = styledButton(label, primary = false, click = click)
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
            localAssets.schemeName?.let { "九宫格键位 · $it" } ?: "九宫格键位状态待读取", localAssets.message,
        ).joinToString("\n")
    }

    private fun importVoiceModel(uri: Uri) {
        if (!VoiceModelOperations.importFrom(applicationContext, uri)) {
            Toast.makeText(this, R.string.voice_model_import_busy, Toast.LENGTH_SHORT).show()
        }
    }

    private fun importTextReranker(uri: Uri) {
        textRerankerDiagResult = null
        if (!textRerankerOps.importFrom(applicationContext, uri)) {
            Toast.makeText(this, R.string.text_reranker_import_busy, Toast.LENGTH_SHORT).show()
        }
    }

    private fun refreshTextReranker() {
        val active = textRerankerOps.models.active()
        val enabled = keyboardPreferences.settings().neuralRerankEnabled
        textRerankerImportButton.isEnabled = !textRerankerOps.busy
        textRerankerTestButton.isEnabled = !textRerankerOps.busy && !runningDiag && active != null
        textRerankerRemoveButton.isEnabled = !textRerankerOps.busy && active != null
        textRerankerToggle.isEnabled = !textRerankerOps.busy

        val badgeActive = active != null && enabled
        textRerankerBadge.text = when {
            textRerankerOps.busy -> getString(R.string.text_reranker_model_processing)
            badgeActive -> "✦ AI 重排已启用 · 离线生效中"
            active != null -> "已导入但已停用 · 当前使用 N-gram"
            else -> "未导入 · 当前使用内置 N-gram 引擎"
        }
        textRerankerBadge.setTextColor(if (badgeActive) aiColor else secondaryText)
        textRerankerBadge.background = roundedRect(if (badgeActive) aiSoft else neutralBtnBg, 12)

        val summary = when {
            active == null -> getString(R.string.text_reranker_model_hint)
            enabled -> "已启用：${active.name} (${formatSizeMb(active.sizeBytes)} MB)"
            else -> "已停用：${active.name} (${formatSizeMb(active.sizeBytes)} MB)"
        }
        textRerankerStatus.text = listOfNotNull(summary, textRerankerOps.outcome?.message).joinToString("\n")

        val stats = NeuralRerankerSession.liveStats
        val liveLine = stats?.let {
            val promoNote = if (it.lastPromoted) "，智能优选「${it.lastTopCandidate}」" else "，首选「${it.lastTopCandidate}」"
            String.format(
                Locale.US,
                "打字实时统计：已重排 %d 次（改写首选 %d 次 · 最近 %.1f ms%s）",
                it.totalRuns,
                it.totalPromotions,
                it.lastLatencyMs,
                promoNote,
            )
        }
        val combinedTelemetry = listOfNotNull(liveLine, textRerankerDiagResult).joinToString("\n")
        textRerankerTelemetry.text = combinedTelemetry
        textRerankerTelemetry.visibility = if (combinedTelemetry.isEmpty()) View.GONE else View.VISIBLE
    }

    private fun formatSizeMb(bytes: Long): String {
        val mb = bytes / (1024.0 * 1024.0)
        return String.format(Locale.US, "%.1f", mb)
    }

    private fun refreshVoiceModel() {
        val active = modelOperations.models.active()?.let {
            "当前模型 · ${it.family} · ${it.id.take(8)} (${directorySizeMb(it.directory)} MB)"
        } ?: getString(R.string.voice_model_missing)
        voiceModelStatus.text = when {
            modelOperations.busy -> getString(R.string.voice_model_processing)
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
        enabledStatus.text = if (enabled) "✓ 系统状态 · 已启用" else "○ 系统状态 · 未启用"
        enabledStatus.setTextColor(if (enabled) accentColor else secondaryText)
        selectedStatus.text = if (selected) "✓ 当前输入法 · 天枢输入法" else "○ 当前输入法 · 其他"
        selectedStatus.setTextColor(if (selected) accentColor else secondaryText)
        chooseInputMethod.isEnabled = enabled
    }

    private fun card(title: String, populate: (LinearLayout) -> Unit): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = GradientDrawable().apply {
            setColor(cardBg)
            cornerRadius = dp(16).toFloat()
            setStroke(dp(1), cardStroke)
        }
        setPadding(dp(16), dp(14), dp(16), dp(16))
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = dp(14) }
        addView(text(title, 17f, bold = true).apply {
            setTextColor(primaryText)
            setPadding(0, 0, 0, dp(8))
        })
        populate(this)
    }

    private fun styledButton(
        label: String,
        primary: Boolean,
        danger: Boolean = false,
        click: () -> Unit,
    ): Button = Button(this).apply {
        text = label
        isAllCaps = false
        textSize = 14.5f
        typeface = if (primary) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        setTextColor(
            when {
                primary -> Color.WHITE
                danger -> dangerText
                else -> primaryText
            },
        )
        background = roundedRect(if (primary) accentColor else neutralBtnBg, 10)
        stateListAnimator = null
        minHeight = dp(44)
        setPadding(dp(14), dp(8), dp(14), dp(8))
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(8) }
        setOnClickListener { click() }
    }

    private fun roundedRect(color: Int, radiusDp: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(radiusDp).toFloat()
    }

    private fun text(value: String, size: Float, bold: Boolean = false) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(primaryText)
        if (bold) typeface = Typeface.DEFAULT_BOLD
        gravity = Gravity.CENTER_VERTICAL
        setPadding(0, dp(3), 0, dp(3))
    }

    private fun refreshHintControls() {
        val settings = keyboardPreferences.settings()
        shuangpinToggle.isChecked = settings.shuangpinHints
        wholeFinalsToggle.isChecked = settings.wholeFinals
        highlightButton.text = "韵母高亮颜色 · ${settings.finalHighlight.label}"
        val visibility = if (settings.shuangpinHints) View.VISIBLE else View.GONE
        wholeFinalsToggle.visibility = visibility
        highlightButton.visibility = visibility
    }

    private fun chooseHighlight() {
        val settings = keyboardPreferences.settings()
        val options = FinalHighlight.entries
        val labels = options.map { option ->
            val sample = "●  eng ang"
            android.text.SpannableString("$sample   ${option.label}").apply {
                val color = Color.parseColor(option.color(settings.themePreset, darkMode))
                setSpan(android.text.style.ForegroundColorSpan(color), 0, sample.length, 0)
            }
        }
        AlertDialog.Builder(this).setTitle("韵母高亮颜色")
            .setSingleChoiceItems(labels.toTypedArray(), settings.finalHighlight.ordinal) { dialog, index ->
                keyboardPreferences.preferences.edit().putString(ImePreferences.HighlightColor, options[index].name).apply()
                dialog.dismiss()
            }
            .setNegativeButton("取消", null).show()
    }

    private fun toggle(label: String, key: String, initial: Boolean) = Switch(this).apply {
        text = label
        textSize = 15f
        setTextColor(primaryText)
        minHeight = dp(46)
        isChecked = initial
        setOnCheckedChangeListener { _, checked -> keyboardPreferences.preferences.edit().putBoolean(key, checked).apply() }
    }

    private fun addSlider(content: LinearLayout, title: String, key: String, lower: Int, upper: Int, initial: Int, format: (Int) -> String) {
        val label = text("$title · ${format(initial)}", 14.5f).apply { setTextColor(secondaryText) }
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
        id = View.generateViewId()
        hint = label
        setTextColor(primaryText)
        setHintTextColor(secondaryText)
        background = roundedRect(inputBg, 10)
        setPadding(dp(12), dp(10), dp(12), dp(10))
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(8) }
        setSingleLine()
        inputType = type
        imeOptions = action
        isSaveEnabled = false
    }

    private fun dp(size: Int) = (resources.displayMetrics.density * size).roundToInt()
}
