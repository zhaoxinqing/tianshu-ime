package org.zacard.migalaime.app

import android.graphics.RectF
import android.os.Build
import android.os.Looper
import android.os.SystemClock
import android.text.InputFilter
import android.text.InputType
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.TextAttribute
import android.widget.EditText
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import org.zacard.migalaime.spi.MigalaNative
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class ProductionLegacyCommitTest : ProductionCommitTest()

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
open class ProductionCommitTest {
    @Test fun stockEditorReceivesWholeAndSegmentedChineseFromServiceAndTouch() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            assertEquals("abcdef", h.edit.text.toString())
            h.tap("中国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())

            h.open()
            h.typePhrase()
            h.tap("中")
            assertEquals("abcde中f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())
            h.tap("国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(2, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t2"), h.rows())
        }
    }

    @Test fun truncationDoesNotLearnOrDispatchAgain() {
        Harness().use { h ->
            h.open(limit = 7)
            h.typePhrase()
            h.tap("中国")
            h.drain()
            h.drain()
            assertEquals("abcde中f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(emptyList<String>(), h.rows())
        }
    }

    @Test fun sameCaretExternalRewriteBlocksOldCandidateWithoutWrites() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.edit.setText("abcXYf")
            h.edit.setSelection(5)
            h.tap("中国")
            assertEquals("abcXYf", h.edit.text.toString())
            assertEquals(0, h.input.dispatched)
            assertEquals(emptyList<String>(), h.rows())
            assertTrue(h.keys().any { h.label(it) == "中国" })
        }
    }

    @Test fun staleComposingCallbackDoesNotBlockNextCandidate() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            assertTrue(h.input.setComposingRegion(6, 7))
            assertTrue(h.input.finishComposingText())
            h.typePhrase()
            h.tap("中国")
            assertEquals("abcde中国中国f", h.edit.text.toString())
            assertEquals(9, h.edit.selectionStart)

            // The editor had briefly reported an active span at caret 7. Its
            // callback reaches the IME after a confirmed commit moved to 9.
            h.selectionCallback(5, 7, 6, 7)
            h.selectionCallback(7, 9, -1, -1)
            h.typePhrase()
            h.tap("中国")
            assertEquals("API ${Build.VERSION.SDK_INT}", "abcde中国中国中国f" to 3,
                h.edit.text.toString() to h.input.dispatched)
            assertEquals(3, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t3"), h.rows())
        }
    }

    @Test fun sameCaretComposingStartAndEndControlLegacySubmission() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            assertTrue(h.input.setComposingRegion(1, 3))
            h.selectionCallback(5, 5, 1, 3)
            if (Build.VERSION.SDK_INT < 34) {
                h.tap("中国")
                assertEquals("abcdef", h.edit.text.toString())
                assertEquals(0, h.input.dispatched)
                assertEquals(emptyList<String>(), h.rows())
                assertTrue(h.keys().any { h.label(it) == "中国" })
            }
            assertTrue(h.input.finishComposingText())
            h.selectionCallback(5, 5, -1, -1)
            h.tap("中国")
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())
        }
    }

    @Test fun lateEndCannotClearNewSameCaretComposing() {
        for (acknowledged in listOf(false, true)) Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            if (acknowledged) h.selectionCallback(5, 7, -1, -1)
            val baseline = h.rows()
            h.typePhrase()
            assertTrue(h.input.setComposingRegion(6, 7))
            h.selectionCallback(7, 7, 6, 7)
            h.selectionCallback(5, 5, -1, -1)
            h.selectionCallback(5, 7, -1, -1)
            if (Build.VERSION.SDK_INT < 34) {
                h.tap("中国")
                assertEquals("abcde中国f", h.edit.text.toString())
                assertEquals(1, h.input.dispatched)
                assertEquals(baseline, h.rows())
            }
            assertTrue(h.input.finishComposingText())
            h.selectionCallback(7, 7, -1, -1)
            h.tap("中国")
            assertEquals("abcde中国中国f", h.edit.text.toString())
            assertEquals(2, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t${if (acknowledged) 4 else 2}"), h.rows())
        }
    }

    @Test fun externalSelectionPreservesCandidatesAndCaretMoveRetiresThem() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.edit.setSelection(3, 5)
            h.serviceSelection(5, 5, 3, 5, -1, -1)
            h.tap("中国")
            assertEquals("abcdef", h.edit.text.toString())
            assertEquals(0, h.input.dispatched)
            assertEquals(emptyList<String>(), h.rows())
            h.edit.setSelection(5)
            h.serviceSelection(3, 5, 5, 5, -1, -1)
            h.tap("中国")
            assertEquals("abcde中国f", h.edit.text.toString())
            h.typePhrase()
            h.edit.setSelection(1)
            h.selectionCallback(7, 1, -1, -1)
            assertTrue(h.keys().none { h.label(it) == "中国" })
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t1"), h.rows())
        }
    }

    @Test fun focusReplacementDiscardsOldComposingStateAndUsesNewEditor() {
        Harness().use { h ->
            h.open()
            h.typePhrase()
            h.tap("中国")
            val old = h.edit
            assertTrue(h.input.setComposingRegion(6, 7))
            h.selectionCallback(7, 7, 6, 7)
            h.open()
            h.typePhrase()
            h.tap("中国")
            assertEquals("abcde中国f", old.text.toString())
            assertEquals("abcde中国f", h.edit.text.toString())
            assertEquals(1, h.input.dispatched)
            assertEquals(listOf("中国\tzhong guo\t2"), h.rows())
        }
    }

    private class CountingConnection(target: InputConnection) : InputConnectionWrapper(target, false) {
        var dispatched = 0

        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            dispatched++
            return super.commitText(text, newCursorPosition)
        }

        override fun replaceText(start: Int, end: Int, text: CharSequence, newCursorPosition: Int, textAttribute: TextAttribute?): Boolean {
            dispatched++
            return super.replaceText(start, end, text, newCursorPosition, textAttribute)
        }
    }

    private class Harness : AutoCloseable {
        private val app = RuntimeEnvironment.getApplication()
        private val controller = Robolectric.buildService(MigalaInputMethodService::class.java).create()
        private val service = controller.get()
        private val coordinator = ReflectionHelpers.getField<InputSessionCoordinator>(service, "coordinator")
        private val worker = ReflectionHelpers.getField<ExecutorService>(coordinator, "worker")
        private val view = service.onCreateInputView() as KeyboardHost
        lateinit var edit: EditText
        lateinit var input: CountingConnection

        fun open(limit: Int? = null) {
            val info = EditorInfo()
            edit = EditText(app).apply {
                inputType = InputType.TYPE_CLASS_TEXT
                setText("abcdef")
                setSelection(5)
                if (limit != null) filters = arrayOf(InputFilter.LengthFilter(limit))
            }
            val real = checkNotNull(edit.onCreateInputConnection(info))
            assertTrue(info.extras == null || info.extras.isEmpty)
            info.initialSelStart = 5
            info.initialSelEnd = 5
            input = CountingConnection(real)
            ReflectionHelpers.setField(service, "mStartedInputConnection", input)
            service.onStartInput(info, false)
            service.onStartInputView(info, false)
            val width = (400 * app.resources.displayMetrics.density).toInt()
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
            view.layout(0, 0, width, view.measuredHeight)
            drain()
        }

        fun typePhrase() {
            for (label in listOf("8 tuv", "1", "4 ghi", "6 mno")) tap(label)
        }

        fun selectionCallback(old: Int, next: Int, cStart: Int, cEnd: Int) {
            serviceSelection(old, old, next, next, cStart, cEnd)
        }

        fun serviceSelection(oldStart: Int, oldEnd: Int, start: Int, end: Int, cStart: Int, cEnd: Int) {
            service.onUpdateSelection(oldStart, oldEnd, start, end, cStart, cEnd)
            drain()
        }

        fun keys(): List<Any> = ReflectionHelpers.getField(view.getChildAt(0), "keys")
        fun label(key: Any): String = ReflectionHelpers.getField(key, "label")

        fun tap(label: String) {
            val child = view.getChildAt(0)
            var key = keys().firstOrNull { label(it) == label }
            if (key == null && label != "∨") {
                tap("∨")
                key = keys().firstOrNull { label(it) == label }
            }
            val bounds: RectF = ReflectionHelpers.getField(checkNotNull(key) { "Missing $label" }, "bounds")
            val time = SystemClock.uptimeMillis()
            for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                val event = MotionEvent.obtain(time, time, action, bounds.centerX(), bounds.centerY(), 0)
                try { assertTrue(child.dispatchTouchEvent(event)) } finally { event.recycle() }
            }
            drain()
        }

        fun drain() {
            repeat(3) {
                worker.submit {}.get(5, TimeUnit.SECONDS)
                shadowOf(Looper.getMainLooper()).idle()
            }
        }

        fun rows(): List<String> {
            val dictionary = app.filesDir.resolve("sys_dict.bin").absolutePath
            val database = app.filesDir.resolve("user_dict.sqlite3").absolutePath
            return MigalaNative.open(dictionary, database).use { observer ->
                observer.exportTsv().lineSequence().filter { it.isNotBlank() && !it.startsWith('#') }
                    .map { it.split('\t').take(3).joinToString("\t") }.toList()
            }
        }

        override fun close() { controller.destroy() }
    }
}
