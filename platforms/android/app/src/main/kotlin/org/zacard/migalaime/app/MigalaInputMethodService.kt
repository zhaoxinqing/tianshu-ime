package org.zacard.migalaime.app

import android.content.SharedPreferences
import android.content.res.Configuration
import android.inputmethodservice.InputMethodService
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodSubtype
import android.widget.Toast
import org.zacard.migalaime.spi.AsrEngineProvider
import org.zacard.migalaime.spi.AsrMode
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.ui.defaultKeyboardPanels
import java.util.ServiceLoader
import java.util.concurrent.Executors

class MigalaInputMethodService : InputMethodService() {
    private lateinit var coordinator: InputSessionCoordinator
    private lateinit var preferences: ImePreferences
    private val main = Handler(Looper.getMainLooper())
    private var host: KeyboardHost? = null
    private var voiceProvider: AsrEngineProvider? = null
    private var voiceGeneration = 0L
    private var englishSubtype = false
    private var engineErrorShown = false
    private val settingsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        coordinator.settings(preferences.settings())
    }

    override fun onCreate() {
        super.onCreate()
        preferences = ImePreferences(this)
        coordinator = InputSessionCoordinator(
            engineFactory = { NativeSessionEngine.open(applicationContext) },
            worker = Executors.newSingleThreadExecutor { Thread(it, "Migala decoder") },
            postToUi = { main.post(it) },
            render = { panel, state -> host?.render(panel, state) },
            voice = ::startVoice,
            reportEngineError = {
                if (!engineErrorShown) {
                    engineErrorShown = true
                    Toast.makeText(this, R.string.engine_unavailable, Toast.LENGTH_SHORT).show()
                }
            },
            reportCandidateRejected = {
                Toast.makeText(this, R.string.candidate_not_committed, Toast.LENGTH_SHORT).show()
            },
            reportUnsupportedCommit = {
                Toast.makeText(this, R.string.selection_commit_unavailable, Toast.LENGTH_SHORT).show()
            },
            reportSelectionRequired = {
                Toast.makeText(this, R.string.insertion_caret_required, Toast.LENGTH_SHORT).show()
            },
            reportEditorComposing = {
                Toast.makeText(this, R.string.editor_composing, Toast.LENGTH_SHORT).show()
            },
            reportContextChanged = {
                Toast.makeText(this, R.string.editor_context_changed, Toast.LENGTH_SHORT).show()
            },
        )
        preferences.preferences.registerOnSharedPreferenceChangeListener(settingsListener)
        coordinator.settings(preferences.settings())
    }

    override fun onCreateInputView(): View {
        return KeyboardHost(this, defaultKeyboardPanels(), coordinator::accept).also {
            host = it
            coordinator.refresh()
        }
    }

    override fun onStartInputView(info: EditorInfo, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        val route = EditorRoute.from(info)
        stopVoice()
        engineErrorShown = false
        host?.resetPanel()
        coordinator.start(EditorActionBridge(::getCurrentInputConnection, route, info.initialSelStart, info.initialSelEnd))
        if (englishSubtype && route.allowChinese) coordinator.accept(KeyboardAction.Switch(Panels.English))
    }

    override fun onStartInput(info: EditorInfo, restarting: Boolean) {
        super.onStartInput(info, restarting)
        stopVoice()
        coordinator.finish()
    }

    override fun onUpdateSelection(oldSelStart: Int, oldSelEnd: Int, newSelStart: Int, newSelEnd: Int, candidatesStart: Int, candidatesEnd: Int) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        coordinator.updateSelection(currentInputConnection, oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        stopVoice()
        coordinator.finish()
    }

    override fun onFinishInput() {
        stopVoice()
        coordinator.finish()
    }

    override fun onCurrentInputMethodSubtypeChanged(newSubtype: InputMethodSubtype) {
        super.onCurrentInputMethodSubtypeChanged(newSubtype)
        englishSubtype = newSubtype.languageTag.startsWith("en")
        coordinator.accept(KeyboardAction.Switch(if (englishSubtype) Panels.English else Panels.Chinese))
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        host?.resetPanel()
        coordinator.refresh()
    }

    override fun onEvaluateFullscreenMode() = false

    private fun startVoice() {
        val token = ++voiceGeneration
        val provider = runCatching {
            voiceProvider ?: ServiceLoader.load(AsrEngineProvider::class.java, javaClass.classLoader)
                .firstOrNull()?.also { voiceProvider = it }
        }.getOrNull()
        val started = provider != null && runCatching {
            provider.start(AsrMode.Dictation) { segment ->
                main.post { if (voiceGeneration == token) coordinator.commitDictation(segment) }
            }
        }.isSuccess
        if (!started) Toast.makeText(this, R.string.voice_model_required, Toast.LENGTH_SHORT).show()
    }

    private fun stopVoice() {
        voiceGeneration++
        voiceProvider?.let { runCatching { it.cancel() } }
    }

    override fun onDestroy() {
        preferences.preferences.unregisterOnSharedPreferenceChangeListener(settingsListener)
        stopVoice()
        voiceProvider?.let { runCatching { it.close() } }
        coordinator.close()
        host = null
        super.onDestroy()
    }
}
