package org.zacard.migalaime.app

import android.Manifest
import android.graphics.RectF
import android.os.Looper
import android.os.SystemClock
import android.text.InputType
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import org.robolectric.shadows.ShadowToast
import org.zacard.migalaime.asr.VoiceCapture
import org.zacard.migalaime.asr.VoiceModels
import org.zacard.migalaime.asr.VoiceSession
import org.zacard.migalaime.spi.AsrEngineProvider
import org.zacard.migalaime.spi.AsrMode
import java.io.File
import java.time.Duration
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class VoiceInputTest {
    @Test fun recordingBannerRequiresAudioAndClearOnCancel() = Harness(blockInference = true).use { h ->
        h.open()
        h.down()
        h.hold()
        h.until { h.status() == h.string(R.string.voice_holding) }
        h.swipeLeft()
        h.up()
        h.until { h.status() == null }
    }

    @Test fun missingModelShowsVisibleSetupStatus() = Harness(model = false).use { h ->
        h.open()
        h.tap()
        assertEquals(h.string(R.string.voice_model_required), h.status())
    }

    @Test fun shortTapStartsDictationAndSecondTapStopsIt() = Harness().use { h ->
        h.open()
        h.tap()
        h.until { h.editor.text.toString() == "你好" }
        assertEquals(AsrMode.Dictation, h.engine.mode)
        h.tap()
        h.until { h.status() == null }
        assertEquals("你好", h.editor.text.toString())
        assertEquals(1, h.opens.get())
        assertEquals(1, h.releases.get())
    }

    @Test fun dictationCleansLiveAndFinalSegmentsAndKeepsEnglishWordsSeparated() = Harness(
        whisper = true,
        segments = listOf("天气很好，温度是 23.5。！", "Hello, U.S..?!", "？！…", "Meet Dr. Smith?!"),
        finalSegment = "Thanks!",
    ).use { h ->
        h.open()
        h.tap()
        h.until { h.editor.text.toString() == "天气很好，温度是 23.5 Hello, U.S. Meet Dr. Smith" }
        h.tap()
        h.until { h.status() == null }
        assertEquals("天气很好，温度是 23.5 Hello, U.S. Meet Dr. Smith Thanks", h.editor.text.toString())
    }

    @Test fun pushToTalkPreservesQuotationAndEmojiAndKeyboardCanStillTypeAStop() = Harness(
        finalSegment = "她说：“好。你呢？”👍，又说：“再见。”！？…",
    ).use { h ->
        val transcript = "她说：“好。你呢？”👍，又说：“再见。”"
        h.open()
        h.down()
        h.hold()
        h.await(h.engine.appended)
        h.up()
        h.until { h.status() == null }
        assertEquals(transcript, h.editor.text.toString())
        h.downLabel("。")
        h.up()
        h.until { h.editor.text.toString() == "$transcript。" }
    }

    @Test fun punctuationOnlyResultDoesNotReplaceTheEditorsSelection() = Harness(
        finalSegment = " 。 ﹖？！... … ",
    ).use { h ->
        h.open()
        h.editor.setText("保留")
        h.editor.selectAll()
        h.down()
        h.hold()
        h.await(h.engine.appended)
        h.up()
        h.until { h.status() == null }
        assertEquals("保留", h.editor.text.toString())
        assertEquals(0, h.editor.selectionStart)
        assertEquals(2, h.editor.selectionEnd)
    }

    @Test fun holdKeepsPreRollAndCommitsOnlyAfterRelease() = Harness().use { h ->
        h.open()
        h.down()
        h.await(h.audioStarted)
        h.hold()
        h.await(h.engine.appended)
        assertEquals("", h.editor.text.toString())
        h.up()
        h.until { h.editor.text.toString() == "你好" }
        assertEquals(AsrMode.PushToTalk, h.engine.mode)
        assertEquals(1, h.releases.get())
    }

    @Test fun leftSwipeCancelsWithoutFinishing() = Harness().use { h ->
        h.open()
        h.down()
        h.hold()
        h.await(h.engine.appended)
        h.swipeLeft()
        h.up()
        h.until { h.releases.get() == 1 }
        assertEquals("", h.editor.text.toString())
        assertEquals(0, h.engine.finishes.get())
    }

    @Test fun focusSwitchAndLateDecoderOutputNeverWriteToEitherEditor() = Harness(blockInference = true).use { h ->
        h.open()
        h.tap()
        h.await(h.engine.appended)
        val original = h.editor
        h.open()
        h.until { h.releases.get() == 1 }
        h.engine.allowResult.countDown()
        h.await(h.engine.cancelled)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("", original.text.toString())
        assertEquals("", h.editor.text.toString())
    }

    @Test fun typingDuringFinishingPreservesPendingRecognitionResult() = Harness(blockFinish = true).use { h ->
        h.open()
        h.down()
        h.hold()
        h.await(h.engine.appended)
        h.up()
        h.await(h.engine.finishing)
        // P1-4: Pressing another key while "正在识别" must NOT cancel and discard the spoken utterance.
        h.tap()
        assertEquals(1, h.opens.get())
        h.engine.allowFinish.countDown()
        h.until { h.editor.text.toString() == "你好" }
    }

    @Test fun changingEditorDropsResultsAlreadyPostedToMainThreadAndResetsSegmentSpacing() = Harness(
        segments = listOf("Hello."),
        finalSegment = "Goodbye?!",
    ).use { h ->
        h.open()
        h.tap()
        h.until { h.editor.text.toString() == "Hello" }
        h.tap()
        // Model finish has posted its final segment, but the main thread has not delivered it.
        h.await(h.engine.cancelled)
        val original = h.editor
        h.open()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("Hello", original.text.toString())
        assertEquals("", h.editor.text.toString())
        h.tap()
        h.until { h.editor.text.toString() == "Hello" }
    }

    @Test fun permissionAndMissingModelPreventRecording() {
        Harness(granted = false).use { h ->
            h.open()
            h.tap()
            val intent = shadowOf(h.controller.get()).nextStartedActivity
            assertEquals(VoicePermissionActivity::class.java.name, intent.component?.className)
            assertEquals(0, h.opens.get())
        }
        Harness(model = false).use { h ->
            h.open()
            h.tap()
            assertEquals(0, h.opens.get())
            assertEquals("", h.editor.text.toString())
        }
    }

    @Test fun runtimePermissionDenialShowsFeedback() {
        val controller = Robolectric.buildActivity(VoicePermissionActivity::class.java).create()
        val activity = controller.get()
        activity.onRequestPermissionsResult(1, arrayOf(Manifest.permission.RECORD_AUDIO),
            intArrayOf(android.content.pm.PackageManager.PERMISSION_DENIED))
        assertTrue(activity.isFinishing)
        assertEquals(activity.getString(R.string.voice_permission_denied), ShadowToast.getTextOfLatestToast())
        controller.destroy()
    }

    @Test fun hidingImeStopsCaptureAndReleasesIdleEngine() = Harness(idleMillis = 25).use { h ->
        h.open()
        h.down()
        h.hold()
        h.await(h.engine.appended)
        h.controller.get().onWindowHidden()
        h.until { h.releases.get() == 1 }
        h.await(h.engine.closed)
        assertEquals("", h.editor.text.toString())
    }

    @Test fun passwordFieldsHideMicrophone() = Harness().use { h ->
        h.open(InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        assertNull(h.key())
        assertEquals(0, h.opens.get())
    }

    @Test fun longPressSpacebarStartsPushToTalkAndCommitsOnRelease() = Harness().use { h ->
        h.open()
        h.downLabel("空格")
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(260))
        h.await(h.engine.appended)
        assertEquals("", h.editor.text.toString())
        h.up()
        h.until { h.editor.text.toString() == "你好" }
        assertEquals(AsrMode.PushToTalk, h.engine.mode)
        assertEquals(1, h.releases.get())
    }

    private class SyntheticEngine(
        blocked: Boolean,
        blockFinish: Boolean,
        private val segments: List<String>,
        private val finalSegment: String,
        private val whisper: Boolean,
    ) : AsrEngineProvider {
        val appended = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val allowResult = CountDownLatch(if (blocked) 1 else 0)
        val finishes = AtomicInteger()
        val finishing = CountDownLatch(1)
        val allowFinish = CountDownLatch(if (blockFinish) 1 else 0)
        @Volatile var mode: AsrMode? = null
        private var segment: ((String) -> Unit)? = null
        override fun load(modelDirectory: File) {
            require(VoiceModels.family(modelDirectory) == if (whisper) "Whisper" else "SenseVoice")
        }
        override fun start(mode: AsrMode, onSegment: (String) -> Unit) { this.mode = mode; segment = onSegment }
        override fun append(samples: ShortArray) {
            check(samples[0] == 2000.toShort())
            appended.countDown()
            check(allowResult.await(5, TimeUnit.SECONDS))
            if (mode == AsrMode.Dictation) segments.forEach { segment?.invoke(it) }
        }
        override fun finish(): String {
            finishes.incrementAndGet()
            finishing.countDown()
            check(allowFinish.await(5, TimeUnit.SECONDS))
            if (mode == AsrMode.PushToTalk) return finalSegment.ifEmpty { "你好。" }
            segment?.invoke(finalSegment)
            return ""
        }
        override fun cancel() { cancelled.countDown() }
        override fun close() = closed.countDown()
    }

    private class Harness(
        granted: Boolean = true,
        model: Boolean = true,
        blockInference: Boolean = false,
        blockFinish: Boolean = false,
        idleMillis: Long = 180_000,
        whisper: Boolean = false,
        segments: List<String> = listOf("你好"),
        finalSegment: String = "",
    ) : AutoCloseable {
        private val app = RuntimeEnvironment.getApplication()
        val controller = Robolectric.buildService(MigalaInputMethodService::class.java).create()
        private val service = controller.get()
        private val activity = Robolectric.buildActivity(android.app.Activity::class.java).setup().get()
        private val host = service.onCreateInputView() as KeyboardHost
        val engine = SyntheticEngine(blockInference, blockFinish, segments, finalSegment, whisper)
        val opens = AtomicInteger()
        val releases = AtomicInteger()
        val audioStarted = CountDownLatch(1)
        lateinit var editor: EditText
        private var touchBounds = RectF()
        private var touchTime = 0L

        init {
            val root = app.voiceModelRoot()
            root.deleteRecursively()
            if (model) {
                val archive = if (whisper) voiceZip("encoder.int8.onnx", "decoder.int8.onnx", "silero_vad.onnx", "tokens.txt")
                else senseFixture()
                VoiceModels(root).importArchive(archive.inputStream()) {}
            }
            if (granted) shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)
            else shadowOf(app).denyPermissions(Manifest.permission.RECORD_AUDIO)
            service.voiceSession.close()
            service.voiceSession = VoiceSession(createEngine = { engine }, idleMillis = idleMillis, capture = {
                opens.incrementAndGet()
                object : VoiceCapture {
                    private val stopped = CountDownLatch(1)
                    private var sent = false
                    override fun read(buffer: ShortArray): Int {
                        audioStarted.countDown()
                        if (sent) {
                            check(stopped.await(5, TimeUnit.SECONDS))
                            return -1
                        }
                        sent = true
                        buffer.fill(2000)
                        return buffer.size
                    }
                    override fun stop() = stopped.countDown()
                    override fun close() { releases.incrementAndGet() }
                }
            })
            activity.setContentView(host)
        }

        fun open(type: Int = InputType.TYPE_CLASS_TEXT, options: Int = 0) {
            editor = EditText(app).apply { inputType = type }
            val info = EditorInfo()
            val input = checkNotNull(editor.onCreateInputConnection(info))
            info.imeOptions = options
            info.initialSelStart = 0
            info.initialSelEnd = 0
            ReflectionHelpers.setField(service, "mStartedInputConnection", input)
            service.onStartInput(info, false)
            service.onStartInputView(info, false)
            host.measure(View.MeasureSpec.makeMeasureSpec(400, View.MeasureSpec.EXACTLY), 0)
            host.layout(0, 0, 400, host.measuredHeight)
        }

        fun status() = host.getChildAt(0).contentDescription?.toString()
        fun string(id: Int) = service.getString(id)

        fun key(label: String = "🎤"): RectF? {
            val keys = ReflectionHelpers.getField<List<Any>>(host.getChildAt(0), "keys")
            return keys.firstOrNull { ReflectionHelpers.getField<String>(it, "label") == label }
                ?.let { ReflectionHelpers.getField<RectF>(it, "bounds") }
        }
        fun down() = downLabel("🎤")
        fun downLabel(label: String) { touchBounds = checkNotNull(key(label)); touchTime = SystemClock.uptimeMillis(); touch(MotionEvent.ACTION_DOWN) }
        fun up() = touch(MotionEvent.ACTION_UP)
        fun tap() { down(); up() }
        fun hold() = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(230))
        fun swipeLeft() = touch(MotionEvent.ACTION_MOVE, 40 * app.resources.displayMetrics.density)
        private fun touch(action: Int, shift: Float = 0f) {
            val event = MotionEvent.obtain(touchTime, SystemClock.uptimeMillis(), action,
                touchBounds.centerX() - shift, touchBounds.centerY(), 0)
            try { assertTrue(host.getChildAt(0).dispatchTouchEvent(event)) } finally { event.recycle() }
        }
        fun await(latch: CountDownLatch) = assertTrue(latch.await(5, TimeUnit.SECONDS))
        fun until(condition: () -> Boolean) {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            do {
                shadowOf(Looper.getMainLooper()).idle()
                if (condition()) return
                Thread.sleep(5)
            } while (System.nanoTime() < deadline)
            fail("Voice operation did not complete")
        }
        override fun close() {
            engine.allowResult.countDown()
            engine.allowFinish.countDown()
            controller.destroy()
        }
    }
}
