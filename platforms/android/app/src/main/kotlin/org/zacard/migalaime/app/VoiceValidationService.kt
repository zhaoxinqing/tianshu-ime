package org.zacard.migalaime.app

import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import org.zacard.migalaime.asr.SherpaEngine
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

internal fun Context.voiceModelRoot() = noBackupFilesDir.resolve("voice-models")

/** Isolates native import self-checks that may terminate on malformed ONNX. */
class VoiceValidationService : Service() {
    private val worker = Executors.newSingleThreadExecutor()
    private val receiver = Messenger(Handler(Looper.getMainLooper()) { request ->
        val file = File(request.data.getString("model") ?: "")
        val reply = request.replyTo
        worker.execute {
            val ok = try {
                require(file.canonicalFile.parentFile == voiceModelRoot().canonicalFile && file.name.startsWith("import-"))
                SherpaEngine().use { it.load(file); it.selfTest() }
                true
            } catch (_: Exception) {
                false
            } catch (_: LinkageError) {
                false
            }
            runCatching { reply.send(Message.obtain(null, if (ok) 1 else 0)) }
        }
        true
    })

    override fun onBind(intent: Intent): IBinder = receiver.binder

    override fun onDestroy() {
        worker.shutdown()
        super.onDestroy()
    }

    companion object {
        /** Must run on a background thread. */
        internal fun validate(context: Context, directory: File) {
            val completed = CountDownLatch(1)
            val passed = AtomicBoolean(false)
            val connection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                    val message = Message.obtain().apply {
                        data.putString("model", directory.absolutePath)
                        replyTo = Messenger(Handler(Looper.getMainLooper()) {
                            passed.set(it.what == 1)
                            completed.countDown()
                            true
                        })
                    }
                    if (runCatching { Messenger(binder).send(message) }.isFailure) completed.countDown()
                }
                override fun onServiceDisconnected(name: ComponentName) { completed.countDown() }
                override fun onBindingDied(name: ComponentName) { completed.countDown() }
                override fun onNullBinding(name: ComponentName) { completed.countDown() }
            }
            check(context.bindService(Intent(context, VoiceValidationService::class.java), connection, Context.BIND_AUTO_CREATE))
            try {
                check(completed.await(120, TimeUnit.SECONDS) && passed.get()) { "Model inference self-test failed" }
            } finally {
                context.unbindService(connection)
            }
        }
    }
}
