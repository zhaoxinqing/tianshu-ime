package org.zacard.migalaime.app

import android.Manifest
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.inputmethodservice.InputMethodService
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodSubtype
import android.widget.Toast
import org.zacard.migalaime.asr.VoiceModels
import org.zacard.migalaime.asr.VoiceSession
import org.zacard.migalaime.spi.AsrMode
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.ui.defaultKeyboardPanels
import java.util.concurrent.Executors

class MigalaInputMethodService : InputMethodService() {
    private lateinit var coordinator: InputSessionCoordinator
    private val localAssets by lazy { LocalAssetOperations.get(this) }
    private val dictionaryObserver = { coordinator.userDictionaryChanged() }
    private lateinit var preferences: ImePreferences
    private val main = Handler(Looper.getMainLooper())
    private var host: KeyboardHost? = null
    internal var voiceSession = VoiceSession()
    private var voiceRun: VoiceSession.Run? = null
    private var voiceMode: AsrMode? = null
    private var stoppingVoice = false
    private var attemptedVoiceDown = false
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
            voice = { handleVoice(KeyboardAction.Voice) },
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
        localAssets.observeDictionary(dictionaryObserver)
        coordinator.settings(preferences.settings())
    }

    override fun onCreateInputView(): View {
        return KeyboardHost(this, defaultKeyboardPanels(), ::handleKeyboardAction).also {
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
        coordinator.start(EditorActionBridge(::getCurrentInputConnection, route, info.initialSelStart, info.initialSelEnd),
            localAssets.schemeRevision)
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
        stopVoice()
        host?.resetPanel()
        coordinator.refresh()
    }

    override fun onEvaluateFullscreenMode() = false

    private fun handleKeyboardAction(action: KeyboardAction) {
        when (action) {
            KeyboardAction.VoiceDown, KeyboardAction.VoiceHold, KeyboardAction.VoiceRelease,
            KeyboardAction.VoiceCancel, KeyboardAction.Voice -> handleVoice(action)
            else -> {
                if (voiceRun != null) stopVoice()
                coordinator.accept(action)
            }
        }
    }

    private fun handleVoice(action: KeyboardAction) {
        if (!coordinator.permitsVoice()) return
        when (action) {
            KeyboardAction.VoiceDown -> {
                if (stoppingVoice) stopVoice()
                attemptedVoiceDown = true
                if (voiceRun == null) beginVoice()
            }
            KeyboardAction.Voice -> {
                val attempted = attemptedVoiceDown
                attemptedVoiceDown = false
                if (voiceMode == AsrMode.Dictation) {
                    if (!stoppingVoice) finishVoice()
                } else {
                    if (voiceRun == null && !attempted) beginVoice()
                    chooseVoice(AsrMode.Dictation)
                }
            }
            KeyboardAction.VoiceHold -> {
                if (voiceMode == AsrMode.Dictation) finishVoice()
                else chooseVoice(AsrMode.PushToTalk)
            }
            KeyboardAction.VoiceRelease -> {
                attemptedVoiceDown = false
                if (voiceMode == AsrMode.PushToTalk) finishVoice()
            }
            KeyboardAction.VoiceCancel -> stopVoice()
            else -> Unit
        }
    }

    private fun beginVoice() {
        val model = VoiceModels(voiceModelRoot()).active()
        if (model == null) {
            voiceNotice(R.string.voice_model_required)
            return
        }
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            try {
                startActivity(Intent(this, VoicePermissionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: RuntimeException) {
                voiceNotice(R.string.voice_permission_denied)
            }
            return
        }
        coordinator.accept(KeyboardAction.Clear)
        val token = ++voiceGeneration
        voiceRun = voiceSession.start(model, null, segment = { segment ->
            main.post {
                if (voiceGeneration == token && coordinator.permitsVoice()) {
                    coordinator.commitDictation(if (voiceMode == AsrMode.Dictation) punctuate(segment) else segment)
                }
            }
        }, level = { level ->
            main.post {
                if (voiceGeneration == token && !stoppingVoice && coordinator.permitsVoice()) {
                    coordinator.voiceStatus(getString(voiceStatus()), level)
                }
            }
        }, ended = { result ->
            main.post {
                if (voiceGeneration == token) {
                    stopVoice()
                    if (result != VoiceSession.End.Finished) {
                        voiceNotice(if (result == VoiceSession.End.Overflow) R.string.voice_overflow else R.string.voice_failed)
                    }
                }
            }
        })
        coordinator.voiceStatus(getString(voiceStatus()))
    }

    private fun punctuate(text: String): String {
        if (text.lastOrNull() in "。？！.!?…".toList()) return text
        return text + if (text.any { it in '\u3400'..'\u9fff' }) "。" else ". "
    }

    private fun voiceStatus() = when (voiceMode) {
        AsrMode.Dictation -> R.string.voice_listening
        AsrMode.PushToTalk -> R.string.voice_holding
        null -> R.string.voice_preparing
    }

    private fun chooseVoice(mode: AsrMode) {
        val run = voiceRun ?: return
        voiceMode = mode
        run.choose(mode)
        coordinator.voiceStatus(getString(voiceStatus()))
    }

    private fun finishVoice() {
        val run = voiceRun ?: return
        stoppingVoice = true
        run.finish()
        coordinator.voiceStatus(getString(R.string.voice_processing))
    }

    private fun voiceNotice(message: Int) = Toast.makeText(this, message, Toast.LENGTH_SHORT).show()

    private fun stopVoice() {
        voiceGeneration++
        voiceRun?.cancel()
        voiceRun = null
        voiceMode = null
        stoppingVoice = false
        attemptedVoiceDown = false
        coordinator.voiceStatus("")
    }

    override fun onWindowHidden() {
        stopVoice()
        super.onWindowHidden()
    }

    override fun onDestroy() {
        preferences.preferences.unregisterOnSharedPreferenceChangeListener(settingsListener)
        stopVoice()
        voiceSession.close()
        localAssets.removeDictionaryObserver(dictionaryObserver)
        coordinator.close()
        host = null
        super.onDestroy()
    }
}
