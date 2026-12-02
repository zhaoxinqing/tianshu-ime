package org.zacard.migalaime.asr

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import org.zacard.migalaime.spi.AsrEngineProvider
import org.zacard.migalaime.spi.AsrMode
import java.io.Closeable
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Future
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs

interface VoiceCapture : Closeable {
    fun read(buffer: ShortArray): Int
    fun stop()
}

/** The caller checks RECORD_AUDIO before creating a capture. */
@SuppressLint("MissingPermission")
fun microphoneCapture(): VoiceCapture {
    val size = AudioRecord.getMinBufferSize(VOICE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
    check(size > 0)
    val record = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, VOICE_RATE,
        AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(size, 4096))
    try {
        check(record.state == AudioRecord.STATE_INITIALIZED)
        record.startRecording()
        check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING)
    } catch (failure: Exception) {
        record.release()
        throw failure
    }
    return object : VoiceCapture {
        private var closed = false
        override fun read(buffer: ShortArray) = record.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
        @Synchronized override fun stop() {
            if (!closed) runCatching { record.stop() }
        }
        @Synchronized override fun close() {
            if (!closed) {
                closed = true
                record.release()
            }
        }
    }
}

class VoiceSession(
    private val createEngine: () -> AsrEngineProvider = ::SherpaEngine,
    private val capture: () -> VoiceCapture = ::microphoneCapture,
    private val idleMillis: Long = 180_000,
) : Closeable {
    enum class End { Finished, Failed, Overflow }
    private enum class State { Running, Finish, Cancel, Failed, Overflow }

    class Run internal constructor(
        mode: AsrMode?,
        internal val model: VoiceModels.Model,
        internal val segment: (String) -> Unit,
        internal val level: (Int) -> Unit,
        internal val ended: (End) -> Unit,
    ) {
        @Volatile internal var mode = mode
            private set
        private val modeReady = CountDownLatch(if (mode == null) 1 else 0)
        fun choose(value: AsrMode) { mode = value; modeReady.countDown() }
        internal fun awaitMode() = if (modeReady.await(5, TimeUnit.SECONDS)) mode else null

        // 15 seconds of PCM for cold start or temporary inference backpressure.
        internal val audio = ArrayBlockingQueue<ShortArray>(300)
        internal val source = AtomicReference<VoiceCapture?>()
        private val state = AtomicReference(State.Running)
        @Volatile internal var capturing = true
        internal fun running() = state.get() == State.Running
        internal fun accepting() = state.get().let { it == State.Running || it == State.Finish }
        internal fun finishRequested() = state.get() == State.Finish
        internal fun endReason() = when (state.get()) {
            State.Overflow -> End.Overflow
            State.Failed -> End.Failed
            else -> End.Finished
        }
        fun finish() { transition(State.Finish) }
        fun cancel() { state.set(State.Cancel); modeReady.countDown(); audio.clear(); source.get()?.stop() }
        internal fun cancelled() = state.get() == State.Cancel
        internal fun fail() { transition(State.Failed) }
        internal fun overflow() {
            if (state.compareAndSet(State.Finish, State.Overflow)) return
            transition(State.Overflow)
        }
        private fun transition(next: State) {
            if (state.compareAndSet(State.Running, next)) {
                if (next != State.Finish) modeReady.countDown()
                source.get()?.stop()
            }
        }
    }

    private val recorder = ThreadPoolExecutor(
        1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(1),
        { task -> Thread(task, "Migala microphone") },
    )
    private val inference = ScheduledThreadPoolExecutor(1) { task -> Thread(task, "Migala ASR") }.apply {
        removeOnCancelPolicy = true
    }
    private var current: Run? = null
    private var pendingInference: Future<*>? = null
    private var closed = false
    @Volatile private var generation = 0L
    private var engine: AsrEngineProvider? = null // inference thread only
    private var loaded: String? = null
    private var idle: java.util.concurrent.ScheduledFuture<*>? = null

    @Synchronized fun start(model: VoiceModels.Model, mode: AsrMode?, segment: (String) -> Unit,
                            level: (Int) -> Unit, ended: (End) -> Unit): Run {
        check(!closed)
        current?.cancel()
        val token = ++generation
        val run = Run(mode, model, segment, level, ended).also { current = it }
        idle?.cancel(false)
        pendingInference?.cancel(false)
        recorder.queue.clear()
        recorder.execute { record(run) }
        pendingInference = inference.submit { infer(run, token) }
        return run
    }

    private fun record(run: Run) {
        try {
            if (!run.running()) return
            capture().use { source ->
                run.source.set(source)
                val buffer = ShortArray(800)
                var captured = 0
                var frames = 0
                while (run.running()) {
                    val count = source.read(buffer)
                    // stop() may unblock an in-flight read with a valid partial frame.
                    if (!run.accepting()) break
                    if (count <= 0 && run.finishRequested()) break
                    check(count in 1..buffer.size)
                    if (!run.audio.offer(buffer.copyOf(count))) {
                        run.overflow()
                        break
                    }
                    if (frames++ % 2 == 0) run.level((0 until count).maxOf { abs(buffer[it].toInt()) })
                    captured += count
                    val limit = if (run.mode == AsrMode.PushToTalk) MAX_UTTERANCE_SECONDS else 10 * 60
                    if (captured >= limit * VOICE_RATE) run.finish()
                }
            }
        } catch (_: Exception) {
            run.fail()
        } finally {
            run.source.set(null)
            if (!run.accepting()) run.audio.clear()
            run.capturing = false
        }
    }

    private fun infer(run: Run, token: Long) {
        var reason = End.Finished
        try {
            if (!run.accepting()) return
            if (loaded != run.model.id) {
                unload()
                engine = createEngine()
                VoiceModels.loadInstalled(run.model, checkNotNull(engine)::load)
                loaded = run.model.id
            }
            if (!run.accepting()) return
            val currentEngine = checkNotNull(engine)
            fun emit(text: String) {
                if (run.accepting() && text.isNotBlank()) run.segment(text)
            }
            val mode = run.awaitMode() ?: run { run.fail(); return }
            if (!run.accepting()) return
            currentEngine.start(mode, ::emit)
            while (run.accepting() && (run.capturing || run.audio.isNotEmpty())) {
                val frame = run.audio.poll(50, TimeUnit.MILLISECONDS)
                if (frame != null && run.accepting()) currentEngine.append(frame)
            }
            if (run.finishRequested()) emit(currentEngine.finish())
        } catch (_: Exception) {
            run.fail()
            reason = End.Failed
            unload()
        } catch (_: LinkageError) {
            run.fail()
            reason = End.Failed
            unload()
        } finally {
            run.audio.clear()
            runCatching { engine?.cancel() }
            if (!run.cancelled()) run.ended(if (reason == End.Failed) reason else run.endReason())
            scheduleUnload(token)
        }
    }

    @Synchronized private fun scheduleUnload(token: Long) {
        if (!closed && generation == token) {
            current = null
            pendingInference = null
            idle = inference.schedule({ if (generation == token) unload() }, idleMillis, TimeUnit.MILLISECONDS)
        }
    }

    private fun unload() {
        val old = engine
        engine = null
        loaded = null
        old?.close()
    }

    @Synchronized fun trimMemory() {
        if (closed || current != null) return
        val token = generation
        idle?.cancel(false)
        idle = null
        inference.execute { if (generation == token) unload() }
    }

    @Synchronized override fun close() {
        if (closed) return
        closed = true
        generation++
        current?.cancel()
        idle?.cancel(false)
        pendingInference?.cancel(false)
        recorder.queue.clear()
        recorder.shutdown()
        inference.execute(::unload)
        inference.shutdown()
    }
}
