package org.zacard.migalaime.app

import android.Manifest
import android.content.ClipboardManager
import android.content.ComponentCallbacks2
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
    private val textRerankerOps by lazy { TextRerankerOperations.get(this) }
    private lateinit var neuralReranker: NeuralRerankerSession
    private val dictionaryObserver = { coordinator.userDictionaryChanged() }
    private val textRerankerObserver = {
        neuralReranker.reloadModel()
        coordinator.refreshAiStatus()
    }
    private lateinit var preferences: ImePreferences
    private val main = Handler(Looper.getMainLooper())
    private var host: KeyboardHost? = null
    internal var voiceSession = VoiceSession()
    private var voiceRun: VoiceSession.Run? = null
    private var voiceMode: AsrMode? = null
    private var stoppingVoice = false
    private var voiceHasAudio = false
    private var voiceNoticeVisible = false
    private var attemptedVoiceDown = false
    private var voiceGeneration = 0L
    private var englishSubtype = false
    private var engineErrorShown = false
    private var lastDismissedClipboard: String? = null
    private val settingsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        coordinator.settings(preferences.settings())
    }

    override fun onCreate() {
        super.onCreate()
        preferences = ImePreferences(this)
        neuralReranker = NeuralRerankerSession(
            activeModel = { textRerankerOps.models.active() },
            experiment = {
                if (BuildConfig.DEBUG && preferences.preferences.getBoolean(ImePreferences.SameSpanRerankExperiment, false)) {
                    NeuralRerankerSession.Experiment(minPromotionMargin = 0.7f)
                } else null
            },
        )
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
            reranker = neuralReranker,
        )
        preferences.preferences.registerOnSharedPreferenceChangeListener(settingsListener)
        localAssets.observeDictionary(dictionaryObserver)
        textRerankerOps.observeModelChanges(textRerankerObserver)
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
        val clipSnippet = if (!route.privateInput && route.allowLearning) readRecentClipboardSnippet() else null
        // P0-4: Keep existing KeyboardView alive across editor switches (only reset on config/theme change).
        coordinator.start(
            EditorActionBridge(::getCurrentInputConnection, route, info.initialSelStart, info.initialSelEnd),
            localAssets.schemeRevision,
            clipSnippet,
        )
        if (englishSubtype && route.allowChinese) coordinator.accept(KeyboardAction.Switch(Panels.English))
    }

    override fun onStartInput(info: EditorInfo, restarting: Boolean) {
        super.onStartInput(info, restarting)
        stopVoice()
        coordinator.finish()
    }

    override fun onUpdateSelection(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ) {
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

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
            voiceSession.trimMemory()
            neuralReranker.trimMemory()
        }
    }

    @Deprecated("Platform low-memory callback")
    override fun onLowMemory() {
        super.onLowMemory()
        voiceSession.trimMemory()
        neuralReranker.trimMemory()
    }

    override fun onEvaluateFullscreenMode() = false

    private fun handleKeyboardAction(action: KeyboardAction) {
        when (action) {
            KeyboardAction.OpenSettings -> {
                if (voiceRun != null && !stoppingVoice) stopVoice()
                try {
                    startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                } catch (_: RuntimeException) {
                    Unit
                }
            }
            KeyboardAction.DismissKeyboard -> {
                stopVoice()
                requestHideSelf(0)
            }
            KeyboardAction.TogglePinyin -> {
                if (voiceRun != null && !stoppingVoice) stopVoice()
                val next = preferences.settings().chineseMode.next()
                preferences.setChineseMode(next)
                coordinator.settings(preferences.settings())
            }
            is KeyboardAction.SetMode -> {
                if (voiceRun != null && !stoppingVoice) stopVoice()
                preferences.setChineseMode(action.mode)
                coordinator.settings(preferences.settings())
            }
            is KeyboardAction.SetOneHanded -> {
                preferences.setOneHanded(action.mode)
                coordinator.settings(preferences.settings())
            }
            KeyboardAction.DismissClipboard -> {
                coordinator.accept(action)
            }
            KeyboardAction.PasteClipboard -> {
                coordinator.accept(action)
            }
            KeyboardAction.VoiceDown, KeyboardAction.VoiceHold, KeyboardAction.VoiceRelease,
            KeyboardAction.VoiceCancel, KeyboardAction.Voice -> handleVoice(action)
            else -> {
                // P1-4: Never discard an in-flight recognition ("正在识别") when the user taps another key.
                if (voiceNoticeVisible || (voiceRun != null && !stoppingVoice)) stopVoice()
                coordinator.accept(action)
            }
        }
    }

    private fun handleVoice(action: KeyboardAction) {
        if (!coordinator.permitsVoice()) return
        when (action) {
            KeyboardAction.VoiceDown -> {
                if (stoppingVoice) return
                attemptedVoiceDown = true
                if (voiceRun == null) beginVoice()
            }
            KeyboardAction.Voice -> {
                val attempted = attemptedVoiceDown
                attemptedVoiceDown = false
                if (stoppingVoice) return
                if (voiceMode == AsrMode.Dictation) {
                    finishVoice()
                } else {
                    if (voiceRun == null && !attempted) beginVoice()
                    chooseVoice(AsrMode.Dictation)
                }
            }
            KeyboardAction.VoiceHold -> {
                if (stoppingVoice) return
                if (voiceMode == AsrMode.Dictation) finishVoice()
                else chooseVoice(AsrMode.PushToTalk)
            }
            KeyboardAction.VoiceRelease -> {
                attemptedVoiceDown = false
                if (voiceMode == AsrMode.PushToTalk && !stoppingVoice) finishVoice()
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
            voiceNotice(R.string.voice_permission_needed)
            try {
                startActivity(Intent(this, VoicePermissionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: RuntimeException) {
                voiceNotice(R.string.voice_permission_denied)
            }
            return
        }
        coordinator.accept(KeyboardAction.Clear)
        val token = ++voiceGeneration
        var previousSegment = ""
        voiceRun = voiceSession.start(model, null, segment = { segment ->
            main.post {
                if (voiceGeneration == token && coordinator.permitsVoice()) {
                    coordinator.commitDictation(segment, previousSegment)?.let { previousSegment = it }
                }
            }
        }, level = { level ->
            main.post {
                if (voiceGeneration == token && !stoppingVoice && coordinator.permitsVoice()) {
                    voiceHasAudio = true
                    coordinator.voiceStatus(getString(voiceStatus()), level, recording = true)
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

    private fun voiceStatus() = if (!voiceHasAudio) R.string.voice_preparing else when (voiceMode) {
        AsrMode.Dictation -> R.string.voice_listening
        AsrMode.PushToTalk -> R.string.voice_holding
        null -> R.string.voice_active
    }

    private fun chooseVoice(mode: AsrMode) {
        val run = voiceRun ?: return
        voiceMode = mode
        run.choose(mode)
        coordinator.voiceStatus(getString(voiceStatus()), recording = voiceHasAudio)
    }

    private fun finishVoice() {
        val run = voiceRun ?: return
        stoppingVoice = true
        run.finish()
        coordinator.voiceStatus(getString(R.string.voice_processing))
    }

    private fun voiceNotice(message: Int) {
        val token = ++voiceGeneration
        voiceNoticeVisible = true
        coordinator.voiceStatus(getString(message), error = true)
        main.postDelayed({
            if (voiceGeneration == token && voiceRun == null) {
                voiceNoticeVisible = false
                coordinator.voiceStatus("")
            }
        }, 4000)
    }

    private fun stopVoice() {
        voiceGeneration++
        voiceRun?.cancel()
        voiceRun = null
        voiceMode = null
        stoppingVoice = false
        voiceHasAudio = false
        voiceNoticeVisible = false
        attemptedVoiceDown = false
        coordinator.voiceStatus("")
    }

    private fun readRecentClipboardSnippet(): String? = runCatching {
        val clipboard = getSystemService(ClipboardManager::class.java) ?: return null
        if (!clipboard.hasPrimaryClip()) return null
        val desc = clipboard.primaryClipDescription
        // Skip sensitive/password clipboard items on Android 13+
        if (android.os.Build.VERSION.SDK_INT >= 33 && desc?.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true) {
            return null
        }
        val raw = clipboard.primaryClip?.getItemAt(0)?.text?.toString()?.trim().orEmpty()
        if (raw.isEmpty() || raw.length > 80 || raw == lastDismissedClipboard) return null
        lastDismissedClipboard = raw
        raw.replace('\n', ' ').replace('\r', ' ')
    }.getOrNull()

    override fun onWindowHidden() {
        stopVoice()
        super.onWindowHidden()
    }

    override fun onDestroy() {
        preferences.preferences.unregisterOnSharedPreferenceChangeListener(settingsListener)
        stopVoice()
        voiceSession.close()
        localAssets.removeDictionaryObserver(dictionaryObserver)
        textRerankerOps.removeModelChangeObserver(textRerankerObserver)
        coordinator.close()
        neuralReranker.close()
        host = null
        super.onDestroy()
    }
}
