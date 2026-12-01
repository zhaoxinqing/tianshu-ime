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
import android.os.Process
import org.zacard.migalaime.asr.SherpaEngine
import org.zacard.migalaime.asr.VoiceModels
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

internal fun Context.voiceModelRoot() = noBackupFilesDir.resolve("voice-models")

/** Runs a single native self-check and exits its own process, even if JNI hangs. */
class VoiceValidationService : Service() {
    private val worker = Executors.newSingleThreadExecutor()
    private val watchdog = Executors.newSingleThreadScheduledExecutor()
    private var started = false
    // The kernel releases this lock when the validation process exits.
    @Volatile private var lease: java.io.Closeable? = null
    private val receiver = Messenger(Handler(Looper.getMainLooper()) { request ->
        when (request.what) {
            STOP -> terminate()
            VALIDATE -> if (!started) {
                started = true
                val path = request.data.getString("model").orEmpty()
                val reply = request.replyTo
                worker.execute {
                    val passed = try {
                        val root = voiceModelRoot()
                        val file = File(path).canonicalFile
                        require(file.parentFile == root.canonicalFile && file.name.startsWith("import-"))
                        lease = VoiceModels.validationLease(root)
                        require(file.isDirectory)
                        SherpaEngine().use { it.load(file); it.selfTest() }
                        true
                    } catch (_: Exception) {
                        false
                    } catch (_: LinkageError) {
                        false
                    }
                    runCatching { reply.send(Message.obtain(null, if (passed) PASS else FAIL)) }
                }
            }
        }
        true
    })

    override fun onCreate() {
        super.onCreate()
        watchdog.schedule(::terminate, VALIDATION_SECONDS, TimeUnit.SECONDS)
    }

    override fun onBind(intent: Intent): IBinder = receiver.binder

    override fun onUnbind(intent: Intent): Boolean {
        terminate()
        return false
    }

    private fun terminate() = Process.killProcess(Process.myPid())

    companion object {
        private const val VALIDATE = 1
        private const val STOP = 2
        private const val PASS = 3
        private const val FAIL = 4
        private const val VALIDATION_SECONDS = 120L
        private val main = Handler(Looper.getMainLooper())
        // Accessed on the application model worker. A retry cannot bypass missing death proof.
        private var previous: ValidationExchange? = null

        internal fun validate(context: Context, directory: File) {
            check(previous?.hasExited() != false) { "Previous model verifier is still exiting" }
            val exchange = ValidationExchange()
            previous = exchange
            val connection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                    exchange.connect(
                        watchDeath = { dead -> binder.linkToDeath({ dead() }, 0) },
                        send = {
                            val message = Message.obtain(null, VALIDATE).apply {
                                data.putString("model", directory.absolutePath)
                                replyTo = Messenger(Handler(Looper.getMainLooper()) {
                                    exchange.result(it.what == PASS)
                                    true
                                })
                            }
                            Messenger(binder).send(message)
                        },
                        stop = { Messenger(binder).send(Message.obtain(null, STOP)) },
                    )
                }
                override fun onServiceDisconnected(name: ComponentName) { exchange.unavailable() }
                override fun onBindingDied(name: ComponentName) { exchange.unavailable() }
                override fun onNullBinding(name: ComponentName) { exchange.unavailable() }
            }
            check(context.bindService(Intent(context, VoiceValidationService::class.java), connection, Context.BIND_AUTO_CREATE))
            try {
                val passed = exchange.await(VALIDATION_SECONDS, TimeUnit.SECONDS) { action -> main.post { action() } }
                check(passed) { "Model inference self-test failed" }
            } finally {
                exchange.closeConnection()
                context.unbindService(connection)
            }
        }
    }
}

/** A result or unbind alone does not establish that native code has stopped. */
internal class ValidationExchange {
    private val response = CountDownLatch(1)
    private val death = CountDownLatch(1)
    private var stop: (() -> Unit)? = null
    private var closed = false
    @Volatile private var passed = false

    @Synchronized fun connect(watchDeath: (() -> Unit) -> Unit, send: () -> Unit, stop: () -> Unit) {
        if (closed || this.stop != null) return
        try {
            watchDeath { death.countDown(); response.countDown() }
            this.stop = stop
            send()
        } catch (_: Exception) {
            response.countDown()
        }
    }

    fun result(passed: Boolean) { this.passed = passed; response.countDown() }
    fun unavailable() { response.countDown() }

    fun await(timeout: Long, unit: TimeUnit, exitMillis: Long = 10_000, dispatchStop: (() -> Unit) -> Unit): Boolean {
        val answered = response.await(timeout, unit)
        val stop = synchronized(this) { closed = true; stop }
        if (stop != null && death.count > 0) {
            // A separate watchdog in the service also runs if this Binder send fails.
            dispatchStop { runCatching { stop() } }
            if (!death.await(exitMillis, TimeUnit.MILLISECONDS)) throw VoiceModels.ValidationStillRunning()
        }
        return answered && passed
    }

    @Synchronized fun closeConnection() { closed = true }
    @Synchronized fun hasExited() = stop == null || death.count == 0L
}
