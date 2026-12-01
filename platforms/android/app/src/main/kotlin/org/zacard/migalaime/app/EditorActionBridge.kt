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
    private var selectionStart = initialStart
    private var selectionEnd = initialEnd
    private var composing = false

    fun updateSelection(start: Int, end: Int) {
        selectionStart = start
        selectionEnd = end
    }

    fun commit(value: String, cursorInsidePair: Boolean = false) {
        val input = connection() ?: return
        if (value.isEmpty()) return
        if (input.commitText(value, 1)) {
            composing = false
            if (cursorInsidePair) {
                val extracted = input.getExtractedText(ExtractedTextRequest(), 0)
                if (extracted == null && selectionStart >= 0 && selectionEnd >= 0) {
                    val end = minOf(selectionStart, selectionEnd) + value.length
                    updateSelection(end, end)
                }
                moveCursorBy(-1)
            }
        }
    }

    fun setPreedit(value: String) {
        if (route.privateInput) return
        val input = connection() ?: return
        if (value.isNotEmpty()) {
            composing = input.setComposingText(value, 1)
        } else if (composing) {
            input.beginBatchEdit()
            try {
                input.setComposingText("", 1)
                input.finishComposingText()
            } finally {
                input.endBatchEdit()
                composing = false
            }
        }
    }

    fun abandonPreedit() {
        if (!composing) return
        connection()?.finishComposingText()
        composing = false
    }

    fun backspace() {
        val input = connection() ?: return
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
            before == null -> sendDelete(input)
        }
    }

    fun moveCursorBy(delta: Int) {
        if (delta == 0) return
        val input = connection() ?: return
        val extracted = input.getExtractedText(ExtractedTextRequest(), 0)
        val text = extracted?.text
        if (extracted != null && text != null && extracted.selectionStart in 0..text.length && extracted.selectionEnd in 0..text.length) {
            val start = minOf(extracted.selectionStart, extracted.selectionEnd)
            val end = maxOf(extracted.selectionStart, extracted.selectionEnd)
            val position = moveWithin(text, start, end, delta) + extracted.startOffset
            if (input.setSelection(position, position)) updateSelection(position, position)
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
        if (input.setSelection(position, position)) updateSelection(position, position)
    }

    fun enter() {
        val input = connection() ?: return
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

    private fun sendDelete(input: InputConnection) {
        input.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DEL))
        input.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_DEL))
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
