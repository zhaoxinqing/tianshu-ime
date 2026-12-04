package org.zacard.migalaime.app

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import org.zacard.migalaime.asr.VoiceModels
import java.util.concurrent.Executors

/** One operation across all settings instances. Observers live only while visible. */
internal class VoiceModelOperations(
    val models: VoiceModels,
    private val post: (() -> Unit) -> Unit = { Handler(Looper.getMainLooper()).post(it) },
) {
    data class Outcome(val message: String?)
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "Migala model manager") }
    private val listeners = mutableSetOf<() -> Unit>()
    var busy = false
        private set
    var outcome: Outcome? = null
        private set

    fun observe(listener: () -> Unit) { listeners.add(listener); listener() }
    fun removeObserver(listener: () -> Unit) { listeners.remove(listener) }

    fun recover() {
        submit(null, "语音模型恢复稍后可重试") { }
    }

    fun submit(success: String?, error: String, operation: (VoiceModels) -> Unit): Boolean {
        if (busy) return false
        busy = true
        outcome = null
        notifyObservers()
        worker.execute {
            val result = try {
                models.recover()
                operation(models)
                success
            } catch (_: Exception) {
                error
            }
            post {
                busy = false
                outcome = Outcome(result)
                notifyObservers()
            }
        }
        return true
    }

    private fun notifyObservers() = listeners.toList().forEach { it() }

    companion object {
        private var instance: VoiceModelOperations? = null

        fun get(context: Context): VoiceModelOperations = instance ?: VoiceModelOperations(
            VoiceModels(context.applicationContext.voiceModelRoot()),
        ).also { instance = it }

        fun importFrom(context: Context, uri: Uri) = get(context).submit(
            context.getString(R.string.voice_model_import_success),
            context.getString(R.string.voice_model_import_failed),
        ) { models ->
            checkNotNull(context.contentResolver.openInputStream(uri)).use { input ->
                models.importArchive(input) { VoiceValidationService.validate(context, it) }
            }
        }
    }
}
