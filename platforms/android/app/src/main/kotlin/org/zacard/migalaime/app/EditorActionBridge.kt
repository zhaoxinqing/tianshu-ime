package org.zacard.migalaime.app

import android.os.Build
import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import org.zacard.migalaime.spi.Panels

internal data class EditorRoute(val panel: String, val privateInput: Boolean, val action: Int) {
    val allowChinese: Boolean get() = panel == Panels.Chinese && !privateInput
    val enterLabel: String get() = when (action) {
        EditorInfo.IME_ACTION_SEARCH -> "搜索"
        EditorInfo.IME_ACTION_SEND -> "发送"
        EditorInfo.IME_ACTION_GO -> "前往"
        EditorInfo.IME_ACTION_NEXT -> "下一项"
        EditorInfo.IME_ACTION_DONE -> "完成"
        EditorInfo.IME_ACTION_PREVIOUS -> "上一项"
        else -> "↵"
    }

    companion object {
        fun from(info: EditorInfo): EditorRoute {
            val type = info.inputType and InputType.TYPE_MASK_CLASS
            val variation = info.inputType and InputType.TYPE_MASK_VARIATION
            val numeric = type == InputType.TYPE_CLASS_NUMBER || type == InputType.TYPE_CLASS_PHONE || type == InputType.TYPE_CLASS_DATETIME
            val password = when (type) {
                InputType.TYPE_CLASS_TEXT -> variation in setOf(InputType.TYPE_TEXT_VARIATION_PASSWORD, InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD, InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD)
                InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
                else -> false
            }
            val address = type == InputType.TYPE_CLASS_TEXT && variation in setOf(InputType.TYPE_TEXT_VARIATION_URI, InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS, InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS)
            val panel = when {
                numeric -> Panels.Number
                password || address -> Panels.English
                else -> Panels.Chinese
            }
            val action = if (info.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0) EditorInfo.IME_ACTION_NONE
            else info.imeOptions and EditorInfo.IME_MASK_ACTION
            return EditorRoute(panel, password || info.imeOptions and EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING != 0, action)
                .let { if (it.privateInput && it.panel == Panels.Chinese) it.copy(panel = Panels.English) else it }
        }
    }
}

internal class EditorActionBridge(
    private val connection: () -> InputConnection?,
    val route: EditorRoute,
    initialStart: Int = -1,
    initialEnd: Int = -1,
) {
    private val connectionIdentity = connection()
    private var selection = Range(initialStart, initialEnd)
    private var editorComposing = false
    private var compositionAnchor: EditorContext? = null
    private val expectedSelections = ArrayDeque<Range>()

    fun matches(input: InputConnection?): Boolean = input != null && input === connectionIdentity
    fun isCurrent(): Boolean = activeConnection() != null
    private fun activeConnection(): InputConnection? = connection()?.takeIf(::matches)

    private data class Range(val start: Int, val end: Int) {
        val known get() = start >= 0 && end >= 0
        val first get() = minOf(start, end)
        val last get() = maxOf(start, end)
    }

    private data class EditorContext(val before: String, val after: String, val selection: Range?, val selected: String = "") {
        fun anchor() = copy(before = before.takeLast(CONTEXT))
    }

    data class CandidateCommit(val delivered: Boolean, val confirmed: Boolean = false)

    // The unconfirmed composition is owned entirely by the keyboard. Android does not
    // expose a cross-process token for a composing span or a conditional range edit.
    fun startComposition() {
        if (route.privateInput) return
        compositionAnchor = activeConnection()?.let { readContext(it, CONTEXT) }
        compositionAnchor?.selection?.let(::predict)
    }

    fun discardComposition() { compositionAnchor = null }

    fun commitCandidate(value: String): CandidateCommit {
        if (route.privateInput || editorComposing) return CandidateCommit(false)
        val input = activeConnection() ?: return CandidateCommit(false)
        val window = CONTEXT + value.length
        val before = readContext(input, window)
        val anchor = compositionAnchor
        val range = before?.selection ?: selection.takeIf { it.known }
        if (anchor != null && before != null &&
            (before.before.takeLast(CONTEXT) != anchor.before || before.after != anchor.after ||
                before.selected != anchor.selected ||
                (anchor.selection != null && before.selection != null && anchor.selection != before.selection))) {
            return CandidateCommit(false)
        }
        if (range != null && selection.known && range != selection) return CandidateCommit(false)
        if (!isCurrent()) return CandidateCommit(false)

        val accepted = try {
            if (Build.VERSION.SDK_INT >= 34 && before?.selection != null) {
                if (hasComposingSpan(input) || !isCurrent()) return CandidateCommit(false)
                // Replace the validated selection. Standard commitText can instead replace
                // an unrelated composing range when a remote app has changed it silently.
                input.replaceText(before.selection.first, before.selection.last, value, 1, null)
            } else {
                commitAtEditorSelection(input, value, before, window)
            }
        } catch (_: RuntimeException) {
            false
        }
        if (!accepted || !isCurrent()) return CandidateCommit(false)
        val expected = range?.let { Range(it.first + value.length, it.first + value.length) }
        val after = readContext(input, window)
        val caretMatches = expected == null || after?.selection == null || after.selection == expected
        val textMatches = before != null && after != null &&
            after.before == (before.before + value).takeLast(window) && after.after == before.after && after.selected.isEmpty()
        val changed = before != after
        if (after?.selection != null) predict(after.selection)
        else if (expected != null && (before == null || after == null || textMatches && changed)) predict(expected)
        val confirmed = caretMatches && textMatches && changed
        // Opaque editors can accept input without providing readback. Keep that input
        // usable and skip learning. Observable rejection or truncation ends the phrase.
        val delivered = (before == null || after == null || confirmed) && isCurrent()
        if (delivered) compositionAnchor = after?.anchor()
        return CandidateCommit(delivered, confirmed && delivered)
    }

    private fun commitAtEditorSelection(input: InputConnection, value: String, before: EditorContext?, window: Int): Boolean {
        if (!input.beginBatchEdit()) return false
        return try {
            // commitText prefers the composing region to the selection. Request the editor
            // to finish composing, which preserves text and selection by contract.
            // Remote return values can acknowledge dispatch rather than app execution.
            if (!isCurrent() || !input.finishComposingText() || !isCurrent()) return false
            if (hasComposingSpan(input)) return false
            if (before != null && readContext(input, window) != before) return false
            if (!isCurrent()) return false
            input.commitText(value, 1)
        } finally {
            input.endBatchEdit()
        }
    }

    private fun hasComposingSpan(input: InputConnection): Boolean {
        // Available to some local connections. Android's remote IME connection can
        // return null, so this is additional evidence and never a span ownership test.
        if (Build.VERSION.SDK_INT < 33) return false
        return input.takeSnapshot()?.compositionStart?.let { it >= 0 } == true
    }

    private fun readContext(input: InputConnection, beforeLength: Int): EditorContext? {
        if (route.privateInput) return null
        if (Build.VERSION.SDK_INT >= 31) {
            val surrounding = input.getSurroundingText(beforeLength, CONTEXT, 0) ?: return null
            val text = surrounding.text
            val start = minOf(surrounding.selectionStart, surrounding.selectionEnd)
            val end = maxOf(surrounding.selectionStart, surrounding.selectionEnd)
            if (start < 0 || end > text.length) return null
            val absolute = surrounding.offset.takeIf { it >= 0 }?.let { offset ->
                Range(offset + surrounding.selectionStart, offset + surrounding.selectionEnd)
            }
            return EditorContext(text.subSequence(maxOf(0, start - beforeLength), start).toString(),
                text.subSequence(end, minOf(text.length, end + CONTEXT)).toString(), absolute,
                text.subSequence(start, minOf(end, start + CONTEXT)).toString())
        }
        val before = input.getTextBeforeCursor(beforeLength, 0) ?: return null
        val after = input.getTextAfterCursor(CONTEXT, 0) ?: return null
        return EditorContext(before.toString(), after.toString(), null)
    }

    fun updateSelection(start: Int, end: Int) { selection = Range(start, end) }

    fun commit(value: String, cursorInsidePair: Boolean = false): Boolean {
        val input = activeConnection() ?: return false
        if (value.isEmpty()) return true
        val accepted = try {
            input.commitText(value, 1)
        } catch (_: RuntimeException) {
            false
        }
        if (accepted && selection.known) {
            val caret = selection.first + value.length
            predict(caret)
            if (cursorInsidePair) {
                if (route.privateInput) {
                    val inside = caret - 1
                    if (input.setSelection(inside, inside)) predict(inside)
                } else moveCursorBy(-1)
            }
        } else if (accepted && cursorInsidePair) moveCursorBy(-1)
        return accepted
    }

    private fun predict(caret: Int) = predict(Range(caret, caret))

    private fun predict(next: Range) {
        if (next == selection) return
        selection = next
        if (expectedSelections.size == 32) expectedSelections.removeFirst()
        expectedSelections.addLast(next)
    }

    fun backspace() {
        val input = activeConnection() ?: return
        if (route.privateInput) {
            // The editor handles selected text, code points, and password transformations.
            sendKey(input, KeyEvent.KEYCODE_DEL)
            return
        }
        val selected = input.getSelectedText(0)
        val before = input.getTextBeforeCursor(2, 0)
        val after = input.getTextAfterCursor(1, 0)
        val bisectsPair = before?.lastOrNull()?.isHighSurrogate() == true && after?.firstOrNull()?.isLowSurrogate() == true
        if (!selected.isNullOrEmpty()) {
            val left = before?.lastOrNull()?.isHighSurrogate() == true && selected.first().isLowSurrogate()
            val right = selected.last().isHighSurrogate() && after?.firstOrNull()?.isLowSurrogate() == true
            if ((left || right) && !expandSelection(input, if (left) 1 else 0, if (right) 1 else 0)) return
            if (input.commitText("", 1) && selection.known) predict(selection.first)
            return
        }
        if (bisectsPair) {
            if (input.deleteSurroundingText(1, 1)) predictDeletion(1)
            return
        }
        val last = before?.lastOrNull()
        val units = when {
            last?.isLowSurrogate() == true && before.getOrNull(before.length - 2)?.isHighSurrogate() == true -> 2
            last != null && !last.isSurrogate() -> 1
            else -> null
        }
        if (input.deleteSurroundingTextInCodePoints(1, 0)) {
            if (units != null) predictDeletion(units)
        } else if (units != null) {
            if (input.deleteSurroundingText(units, 0)) predictDeletion(units)
        } else if (before == null) sendKey(input, KeyEvent.KEYCODE_DEL)
    }

    private fun predictDeletion(units: Int) {
        if (selection.known) predict((selection.first - units).coerceAtLeast(0))
    }

    fun moveCursorBy(delta: Int) {
        if (delta == 0) return
        val input = activeConnection() ?: return
        if (route.privateInput) {
            val key = if (delta < 0) KeyEvent.KEYCODE_DPAD_LEFT else KeyEvent.KEYCODE_DPAD_RIGHT
            repeat(kotlin.math.abs(delta.toLong()).coerceAtMost(128).toInt()) { sendKey(input, key) }
            return
        }
        val units = (kotlin.math.abs(delta.toLong()).coerceAtMost(128) * 2 + 2).toInt()
        if (Build.VERSION.SDK_INT >= 31) {
            val around = input.getSurroundingText(units, units, 0)
            if (around != null && around.offset >= 0 &&
                around.selectionStart in 0..around.text.length && around.selectionEnd in 0..around.text.length) {
                val start = minOf(around.selectionStart, around.selectionEnd)
                val end = maxOf(around.selectionStart, around.selectionEnd)
                val position = moveWithin(around.text, start, end, delta) + around.offset
                if (input.setSelection(position, position)) predict(position)
                return
            }
        }
        if (!selection.known) return
        val before = input.getTextBeforeCursor(units, 0) ?: return
        val after = input.getTextAfterCursor(units, 0) ?: return
        val selected = input.getSelectedText(0) ?: ""
        if (selection.last - selection.first != selected.length) return
        val local = moveWithin(before.toString() + selected + after, before.length, before.length + selected.length, delta)
        val position = (selection.first - before.length + local).coerceAtLeast(0)
        if (input.setSelection(position, position)) predict(position)
    }

    fun selectionChanged(oldStart: Int, oldEnd: Int, start: Int, end: Int, composingStart: Int, composingEnd: Int): Boolean {
        val next = Range(start, end)
        if (route.privateInput) {
            selection = next
            return false
        }
        val appSpan = composingStart >= 0 && composingEnd > composingStart
        val expected = expectedSelections.indexOf(next)
        if (!appSpan && !editorComposing && next == selection) {
            if (expected >= 0) expectedSelections.removeAt(expected)
            return false
        }
        // A late callback can report an earlier deletion or direct commit. If the
        // editor exposes a live offset, a real move back to that position still wins.
        val old = Range(oldStart, oldEnd)
        if (old != selection || expected >= 0) {
            val actual = activeConnection()?.let(::readSelection)
            if ((actual != null && actual != next) || (actual == null && expected >= 0 && old != selection && !appSpan)) {
                if (expected >= 0) expectedSelections.removeAt(expected)
                return false
            }
        }
        val changed = next != selection || appSpan || editorComposing
        selection = next
        editorComposing = appSpan
        expectedSelections.clear()
        return changed
    }

    private fun readSelection(input: InputConnection): Range? {
        if (Build.VERSION.SDK_INT < 31 || route.privateInput) return null
        val around = input.getSurroundingText(0, 0, 0) ?: return null
        if (around.offset < 0 || around.selectionStart < 0 || around.selectionEnd < 0) return null
        return Range(around.offset + around.selectionStart, around.offset + around.selectionEnd)
    }

    fun enter() {
        val input = activeConnection() ?: return
        if (route.action == EditorInfo.IME_ACTION_NONE || route.action == EditorInfo.IME_ACTION_UNSPECIFIED || !input.performEditorAction(route.action)) {
            commit("\n")
        }
    }

    private fun expandSelection(input: InputConnection, left: Int, right: Int): Boolean {
        val live = readSelection(input) ?: selection
        val start = live.first - left
        val end = live.last + right
        return live.known && start >= 0 && input.setSelection(start, end).also {
            if (it) predict(Range(start, end))
        }
    }

    private fun sendKey(input: InputConnection, key: Int) {
        input.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
        input.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
    }

    private fun moveWithin(text: CharSequence, start: Int, end: Int, delta: Int): Int {
        val left = delta < 0
        var cursor = if (left) start else end
        val steps = (kotlin.math.abs(delta.toLong()) - if (start != end) 1 else 0).coerceAtMost(text.length.toLong()).toInt()
        repeat(steps) {
            if (left && cursor > 0) cursor = Character.offsetByCodePoints(text, cursor, -1)
            if (!left && cursor < text.length) cursor = Character.offsetByCodePoints(text, cursor, 1)
        }
        if (cursor in 1 until text.length && Character.isSurrogatePair(text[cursor - 1], text[cursor])) {
            cursor += if (left) -1 else 1
        }
        return cursor
    }
    private companion object {
        const val CONTEXT = 32
    }
}
