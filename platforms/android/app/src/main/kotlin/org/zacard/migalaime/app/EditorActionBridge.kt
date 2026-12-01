package org.zacard.migalaime.app

import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedTextRequest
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
    private var selectionStart = initialStart
    private var selectionEnd = initialEnd
    private var preedit: Range? = null
    private val expectedUpdates = ArrayDeque<SelectionUpdate>()

    fun matches(input: InputConnection?): Boolean = input != null && input === connectionIdentity
    fun isCurrent(): Boolean = activeConnection() != null
    private fun activeConnection(): InputConnection? = connection()?.takeIf(::matches)

    data class CandidateCommit(val delivered: Boolean, val confirmed: Boolean = false)

    fun commitCandidate(value: String): CandidateCommit {
        val input = activeConnection() ?: return CandidateCommit(false)
        val current = liveSelection(input)
        if (current != null && selectionStart >= 0 && selectionEnd >= 0 && current != Range(selectionStart, selectionEnd)) {
            return CandidateCommit(false)
        }
        val span = preedit
        val start = span?.start ?: current?.let { minOf(it.start, it.end) } ?: minOf(selectionStart, selectionEnd)
        // Remove the preedit first so a no-op commit cannot be mistaken for
        // acceptance when the candidate text already matches the visible preedit.
        val before = current?.takeIf { span != null }?.let { textLength(input) }
        val removed = clearPreedit()
        val after = before?.let { textLength(input) }
        if (span != null && (removed == false || (before != null && after != null && before - after != span.end - span.start))) {
            return CandidateCommit(false)
        }
        if (!commit(value) || !isCurrent()) return CandidateCommit(false)
        val caret = start + value.length
        val actual = liveSelection(input)
        val inserted = input.getTextBeforeCursor(value.length, 0)?.toString()
        val verifiedRemoval = span == null || (before != null && after != null && removed == true)
        val confirmed = verifiedRemoval && start >= 0 && actual == Range(caret, caret) && inserted == value
        val contradicted = (start >= 0 && actual != null && actual != Range(caret, caret)) || (inserted != null && inserted != value)
        return CandidateCommit(isCurrent() && !contradicted, confirmed)
    }

    private data class Range(val start: Int, val end: Int)
    private data class SelectionUpdate(val selection: Range, val composing: Range?)

    fun updateSelection(start: Int, end: Int) {
        selectionStart = start
        selectionEnd = end
    }

    fun commit(value: String, cursorInsidePair: Boolean = false): Boolean {
        val input = activeConnection() ?: return false
        if (value.isEmpty()) return true
        val accepted = try {
            input.commitText(value, 1)
        } catch (_: RuntimeException) {
            false
        }
        if (accepted) {
            val start = preedit?.start ?: minOf(selectionStart, selectionEnd)
            preedit = null
            if (start >= 0) predict(start + value.length, null)
            if (cursorInsidePair) {
                if (route.privateInput && start >= 0) {
                    val inside = start + value.length - 1
                    if (input.setSelection(inside, inside)) predict(inside, null)
                } else moveCursorBy(-1)
            }
            return true
        }
        return false
    }

    fun setPreedit(value: String) {
        if (route.privateInput) return
        if (value.isEmpty()) {
            clearPreedit()
            return
        }
        val input = activeConnection() ?: return
        val current = preedit ?: liveSelection(input) ?: Range(selectionStart, selectionEnd)
        val start = minOf(current.start, current.end)
        if (input.setComposingText(value, 1)) {
            preedit = if (start < 0) Range(-1, -1) else Range(start, start + value.length)
            if (start >= 0) predict(start + value.length, preedit)
        }
    }

    /** Null means the editor accepted the operation but did not expose a verifiable range. */
    fun clearPreedit(): Boolean? {
        val span = preedit ?: return true
        preedit = null
        val input = activeConnection() ?: return false
        val observed = liveSelection(input)
        val live = observed ?: Range(selectionStart, selectionEnd)
        if (live.start < 0 || live.end < 0) return false
        if (observed == null && live.start == live.end && !input.getSelectedText(0).isNullOrEmpty()) return false
        input.beginBatchEdit()
        try {
            // If the app already removed the span, an empty replacement at a collapsed
            // selection preserves its text. Never replace the app's selected text here.
            if (live.start != live.end && !input.setSelection(live.start, live.start)) return false
            if (!input.setComposingText("", 1)) return false
            input.finishComposingText()
        } finally {
            input.endBatchEdit()
        }
        val after = liveSelection(input)
        val removed = after?.takeIf { span.start >= 0 }?.let { it == Range(span.start, span.start) }
        fun adjusted(position: Int): Int = when {
            removed == false || span.start < 0 || position <= span.start -> position
            position <= span.end -> span.start
            else -> position - (span.end - span.start)
        }
        val restored = Range(adjusted(live.start), adjusted(live.end))
        if (after == restored || input.setSelection(restored.start, restored.end)) {
            updateSelection(restored.start, restored.end)
            expect(SelectionUpdate(restored, null))
        }
        return removed
    }

    private fun predict(caret: Int, span: Range?) {
        updateSelection(caret, caret)
        expect(SelectionUpdate(Range(caret, caret), span))
    }

    private fun expect(update: SelectionUpdate) {
        if (expectedUpdates.size == 32) expectedUpdates.removeFirst()
        expectedUpdates.addLast(update)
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
            input.commitText("", 1)
            return
        }
        if (bisectsPair) {
            input.deleteSurroundingText(1, 1)
            return
        }
        if (input.deleteSurroundingTextInCodePoints(1, 0)) return
        val last = before?.lastOrNull()
        when {
            last?.isLowSurrogate() == true && before.getOrNull(before.length - 2)?.isHighSurrogate() == true -> input.deleteSurroundingText(2, 0)
            last != null && !last.isSurrogate() -> input.deleteSurroundingText(1, 0)
            before == null -> sendKey(input, KeyEvent.KEYCODE_DEL)
        }
    }

    fun moveCursorBy(delta: Int) {
        if (delta == 0) return
        val input = activeConnection() ?: return
        if (route.privateInput) {
            val key = if (delta < 0) KeyEvent.KEYCODE_DPAD_LEFT else KeyEvent.KEYCODE_DPAD_RIGHT
            repeat(kotlin.math.abs(delta.toLong()).coerceAtMost(128).toInt()) { sendKey(input, key) }
            return
        }
        val extracted = input.getExtractedText(ExtractedTextRequest(), 0)
        val text = extracted?.text
        if (extracted != null && text != null && extracted.selectionStart in 0..text.length && extracted.selectionEnd in 0..text.length) {
            val start = minOf(extracted.selectionStart, extracted.selectionEnd)
            val end = maxOf(extracted.selectionStart, extracted.selectionEnd)
            val position = moveWithin(text, start, end, delta) + extracted.startOffset
            if (input.setSelection(position, position)) predict(position, null)
            return
        }
        val start = minOf(selectionStart, selectionEnd)
        val end = maxOf(selectionStart, selectionEnd)
        if (start < 0) return
        val units = (kotlin.math.abs(delta.toLong()).coerceAtMost(128) * 2 + 2).toInt()
        val before = input.getTextBeforeCursor(units, 0) ?: return
        val after = input.getTextAfterCursor(units, 0) ?: return
        val selected = input.getSelectedText(0) ?: ""
        if (end - start != selected.length) return
        val position = (start - before.length + moveWithin(before.toString() + selected + after, before.length, before.length + selected.length, delta)).coerceAtLeast(0)
        if (input.setSelection(position, position)) predict(position, null)
    }

    fun selectionChanged(oldStart: Int, oldEnd: Int, start: Int, end: Int, composingStart: Int, composingEnd: Int): Boolean {
        if (route.privateInput) {
            updateSelection(start, end)
            return false
        }
        val selection = Range(start, end)
        val span = if (composingStart >= 0 && composingEnd > composingStart) Range(composingStart, composingEnd) else null
        val currentSelection = Range(selectionStart, selectionEnd)
        val reported = SelectionUpdate(selection, span)
        val expected = expectedUpdates.indexOf(reported)
        if (expected >= 0 && (reported == SelectionUpdate(currentSelection, preedit) || span != null)) {
            expectedUpdates.removeAt(expected)
            return false
        }
        if (reported == SelectionUpdate(currentSelection, preedit)) return false
        if (Range(oldStart, oldEnd) != currentSelection || selection != currentSelection) {
            val actual = activeConnection()?.let(::liveSelection)
            if (actual != null && actual != selection) return false
        }
        expectedUpdates.clear()
        updateSelection(start, end)
        val owned = preedit
        if (owned != null) {
            if (span == null || (owned.start >= 0 && span != owned)) {
                preedit = null
            } else if (selection == Range(span.end, span.end)) {
                preedit = span
                return false
            } else {
                preedit = span
                clearPreedit()
            }
        }
        return owned != null || currentSelection != selection
    }

    private fun liveSelection(input: InputConnection): Range? {
        val extracted = input.getExtractedText(ExtractedTextRequest().apply { hintMaxChars = 1 }, 0) ?: return null
        if (extracted.selectionStart < 0 || extracted.selectionEnd < 0) return null
        return Range(extracted.startOffset + extracted.selectionStart, extracted.startOffset + extracted.selectionEnd)
    }

    private fun textLength(input: InputConnection): Int? = input.getExtractedText(ExtractedTextRequest(), 0)
        ?.takeIf { it.startOffset == 0 && it.partialStartOffset < 0 }?.text?.length

    fun enter() {
        val input = activeConnection() ?: return
        if (route.action == EditorInfo.IME_ACTION_NONE || route.action == EditorInfo.IME_ACTION_UNSPECIFIED || !input.performEditorAction(route.action)) {
            commit("\n")
        }
    }

    private fun expandSelection(input: InputConnection, left: Int, right: Int): Boolean {
        val extracted = input.getExtractedText(ExtractedTextRequest(), 0)
        val start = extracted?.let { minOf(it.selectionStart, it.selectionEnd) + it.startOffset } ?: minOf(selectionStart, selectionEnd)
        val end = extracted?.let { maxOf(it.selectionStart, it.selectionEnd) + it.startOffset } ?: maxOf(selectionStart, selectionEnd)
        return start >= left && end >= 0 && input.setSelection(start - left, end + right)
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
}
