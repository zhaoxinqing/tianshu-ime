package org.zacard.migalaime.app

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.database.ContentObserver
import android.graphics.Typeface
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
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.Switch
import android.widget.TextView
import kotlin.math.roundToInt

class MainActivity : Activity() {
    private lateinit var keyboardPreferences: ImePreferences
    private lateinit var inputMethods: InputMethodManager
    private lateinit var enabledStatus: TextView
    private lateinit var selectedStatus: TextView
    private val component by lazy { ComponentName(this, MigalaInputMethodService::class.java) }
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
        enabledStatus = text("", 16f)
        selectedStatus = text("", 16f)
        content.addView(enabledStatus)
        content.addView(selectedStatus)
        content.addView(Button(this).apply {
            text = "打开系统输入法设置"
            setOnClickListener { startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) }
        })
        content.addView(Button(this).apply {
            text = "选择当前输入法"
            setOnClickListener { inputMethods.showInputMethodPicker() }
        })

        content.addView(section("键盘设置"))
        val settings = keyboardPreferences.settings()
        content.addView(toggle("按键声韵助记", ImePreferences.ShowKeyHints, settings.showKeyHints))
        content.addView(toggle("按键震动", ImePreferences.Haptics, settings.haptics))
        addSlider(content, "震动强度", ImePreferences.HapticStrength, 1, 3, settings.hapticStrength) {
            listOf("轻", "中", "强")[it - 1]
        }
        addSlider(content, "键盘高度", ImePreferences.HeightPercent, 75, 130, settings.heightPercent) { "$it%" }

        content.addView(section("输入法测试沙盒"))
        content.addView(field("普通文本", InputType.TYPE_CLASS_TEXT, EditorInfo.IME_ACTION_SEARCH))
        content.addView(field("数字", InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL, EditorInfo.IME_ACTION_NEXT))
        content.addView(field("密码", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD, EditorInfo.IME_ACTION_DONE))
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

    override fun onStart() {
        super.onStart()
        listOf(Settings.Secure.ENABLED_INPUT_METHODS, Settings.Secure.DEFAULT_INPUT_METHOD).forEach {
            contentResolver.registerContentObserver(Settings.Secure.getUriFor(it), false, settingsObserver)
        }
        refreshStatus()
    }

    override fun onResume() {
        super.onResume()
        refreshStatus()
    }

    override fun onStop() {
        contentResolver.unregisterContentObserver(settingsObserver)
        super.onStop()
    }

    private fun refreshStatus() {
        val enabled = inputMethods.enabledInputMethodList.any { ComponentName.unflattenFromString(it.id) == component }
        val current = Settings.Secure.getString(contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD)
        val selected = current?.let(ComponentName::unflattenFromString) == component
        enabledStatus.text = if (enabled) "系统状态 · 已启用" else "系统状态 · 未启用"
        selectedStatus.text = if (selected) "当前输入法 · 米旮旯" else "当前输入法 · 其他"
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

    private fun field(label: String, type: Int, action: Int) = EditText(this).apply {
        id = android.view.View.generateViewId()
        hint = label
        setSingleLine()
        inputType = type
        imeOptions = action
        isSaveEnabled = false
    }

    private fun dp(size: Int) = (resources.displayMetrics.density * size).roundToInt()
}
