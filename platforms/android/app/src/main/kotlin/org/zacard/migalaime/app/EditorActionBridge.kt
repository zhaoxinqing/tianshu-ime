package org.zacard.migalaime.app

import android.os.Build
import android.text.InputType
import android.view.KeyCharacterMap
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
    private var detached = false
    private var revision = 0L
    private var selection = Range(initialStart, initialEnd)
    private var reportedComposing = false
    private var composingOnKeyboard = false
    private var compositionAnchor: EditorContext? = null
    private var waitingForCaret = false
    private var insertedSegment = false
    private val expectedSelections = ArrayDeque<Range>()

    fun matches(input: InputConnection?): Boolean = input != null && input === connectionIdentity
    fun isCurrent(): Boolean = activeConnection() != null
    private fun activeConnection(): InputConnection? = if (detached) null else connection()?.takeIf(::matches)

    fun detach() { detached = true }

    private data class Range(val start: Int, val end: Int) {
        val known get() = start >= 0 && end >= 0
        val first get() = minOf(start, end)
        val last get() = maxOf(start, end)
    }

    private data class EditorContext(
        val before: String,
        val after: String,
        val selection: Range,
        val absolute: Boolean,
        val selected: Boolean = selection.start != selection.end,
    ) {
        val splitsSurrogate get() = before.lastOrNull()?.isHighSurrogate() == true && after.firstOrNull()?.isLowSurrogate() == true
        fun anchor() = copy(before = before.takeLast(CONTEXT))
    }

    enum class CommitResult(val blocked: Boolean = false) {
        Blocked(true), SelectionRequired(true), EditorComposing(true), ContextChanged(true),
        Dispatched, Unconfirmed, Confirmed,
    }

    // The unconfirmed composition is owned entirely by the keyboard.
    fun startComposition() {
        if (!route.privateInput) {
            composingOnKeyboard = true
            val token = revision
            val context = activeConnection()?.let { tryReadContext(it, CONTEXT, selection) }
            if (token == revision && isCurrent()) {
                compositionAnchor = context
                // A delayed selection callback must still be able to retire a stale anchor.
                if (!selection.known && context?.absolute == true) predict(context.selection)
            }
        }
    }

    fun discardComposition() {
        revision++
        composingOnKeyboard = false
        compositionAnchor = null
        waitingForCaret = false
        insertedSegment = false
    }

    fun commitCandidate(value: String): CommitResult = insertUnicode(value, checkAnchor = true)

    private fun insertUnicode(value: String, checkAnchor: Boolean, cursorInsidePair: Boolean = false): CommitResult {
        if (route.privateInput) return CommitResult.Blocked
        val input = activeConnection() ?: return CommitResult.Blocked
        val explicitRange = Build.VERSION.SDK_INT >= 34
        if (!explicitRange && reportedComposing) return CommitResult.EditorComposing
        val token = revision
        val cached = selection
        if (cached.known && cached.start != cached.end) return requireCaret(checkAnchor)
        val window = CONTEXT + value.length
        val before = tryReadContext(input, window, cached)
        val range = before?.selection ?: cached
        if (!isCurrent() || token != revision) return CommitResult.Blocked
        if (!explicitRange && reportedComposing) return CommitResult.EditorComposing
        if (before?.selected == true || before?.splitsSurrogate == true) return requireCaret(checkAnchor)
        if (!range.known || (explicitRange && before?.absolute != true)) return CommitResult.Blocked
        if (!explicitRange && before == null) {
            // A null selection read is normal at a caret on older editors. A positive
            // selection read can still rule out insertion when context is unavailable.
            val selected = try { input.getSelectedText(0) } catch (_: RuntimeException) { return CommitResult.Blocked }
            if (!selected.isNullOrEmpty()) return requireCaret(checkAnchor)
        }
        if (range.start > Int.MAX_VALUE - value.length) return CommitResult.Blocked
        if (cached.known && range != cached) return CommitResult.ContextChanged
        if (checkAnchor) {
            val anchor = compositionAnchor
            if (anchor != null && before?.anchor() != anchor) return CommitResult.ContextChanged
            if (explicitRange && anchor == null) return CommitResult.Blocked
        }
        if (!isCurrent() || token != revision || cached != selection) return CommitResult.Blocked
        if (!explicitRange && reportedComposing) return CommitResult.EditorComposing

        val sent = try {
            // Each action sends one operation. A true result can mean only dispatch.
            if (explicitRange) input.replaceText(range.start, range.start, value, 1, null)
            else input.commitText(value, 1)
        } catch (_: RuntimeException) {
            // The editor could have acted before throwing. Do not retry that candidate.
            return CommitResult.Unconfirmed
        }
        if (!sent) return CommitResult.Blocked
        if (!isCurrent() || token != revision) return CommitResult.Unconfirmed
        val expected = Range(range.start + value.length, range.start + value.length)
        val after = tryReadContext(input, window, expected)
        val confirmed = before != null && after?.selection == expected && !after.selected &&
            before.absolute == after.absolute && (after.absolute || after.before != before.before) &&
            after.before == (before.before + value).takeLast(window) && after.after == before.after &&
            isCurrent() && token == revision
        if (after?.absolute == true && isCurrent() && token == revision) predict(after.selection)
        if (!confirmed) return CommitResult.Unconfirmed
        predict(expected)
        if (checkAnchor) {
            compositionAnchor = checkNotNull(after).anchor()
            insertedSegment = true
        }
        if (cursorInsidePair) moveCursorBy(-1)
        return CommitResult.Confirmed
    }

    private fun requireCaret(candidate: Boolean): CommitResult {
        // A tail after partial commit cannot re-anchor away from the confirmed prefix.
        if (candidate && !insertedSegment) waitingForCaret = true
        return CommitResult.SelectionRequired
    }

    private fun tryReadContext(input: InputConnection, beforeLength: Int, fallback: Range): EditorContext? {
        if (route.privateInput) return null
        return try { readContext(input, beforeLength, fallback) } catch (_: RuntimeException) { null }
    }

    private fun readContext(input: InputConnection, beforeLength: Int, fallback: Range): EditorContext? {
        if (Build.VERSION.SDK_INT >= 31) {
            val surrounding = input.getSurroundingText(beforeLength, CONTEXT, 0)
            if (surrounding != null) {
                val text = surrounding.text
                val start = minOf(surrounding.selectionStart, surrounding.selectionEnd)
                val end = maxOf(surrounding.selectionStart, surrounding.selectionEnd)
                if (start < 0 || end > text.length || surrounding.offset > Int.MAX_VALUE - end) return null
                val absolute = surrounding.offset >= 0
                val range = if (absolute) Range(surrounding.offset + surrounding.selectionStart, surrounding.offset + surrounding.selectionEnd)
                else fallback
                return EditorContext(text.subSequence(maxOf(0, start - beforeLength), start).toString(),
                    text.subSequence(end, end + minOf(CONTEXT, text.length - end)).toString(), range, absolute, selected = start != end)
            }
            if (Build.VERSION.SDK_INT >= 34) return null
        }
        val selected = input.getSelectedText(0)
        val before = input.getTextBeforeCursor(beforeLength, 0)?.takeLast(beforeLength)?.toString() ?: return null
        val after = input.getTextAfterCursor(CONTEXT, 0)?.take(CONTEXT)?.toString() ?: return null
        return EditorContext(before, after, fallback, absolute = false, selected = !selected.isNullOrEmpty())
    }

    fun updateSelection(start: Int, end: Int) { selection = Range(start, end) }

    fun commit(value: String, cursorInsidePair: Boolean = false, dictated: Boolean = false): CommitResult {
        if (value.isEmpty()) return CommitResult.Confirmed
        if (!dictated && value.all { it in ' '..'~' || it == '\n' }) {
            return typeKeys(value, cursorInsidePair)
        }
        return insertUnicode(value, checkAnchor = false, cursorInsidePair = cursorInsidePair)
    }

    private fun typeKeys(value: String, cursorInsidePair: Boolean): CommitResult {
        val input = activeConnection() ?: return CommitResult.Blocked
        val events = try {
            if (value == "\n") arrayOf(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER), KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER))
            else KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD).getEvents(value.toCharArray())
        } catch (_: RuntimeException) {
            null
        } ?: return CommitResult.Blocked
        var started = false
        for (event in events) {
            val sent = try { isCurrent() && input.sendKeyEvent(event) } catch (_: RuntimeException) { false }
            if (!sent) {
                return if (started) CommitResult.Unconfirmed else CommitResult.Blocked
            }
            started = true
        }
        if (selection.known) predict(selection.first + value.length)
        if (cursorInsidePair) {
            sendKey(input, KeyEvent.KEYCODE_DPAD_LEFT)
            if (selection.known) predict((selection.first - 1).coerceAtLeast(0))
        }
        return CommitResult.Dispatched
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
            sendKey(input, KeyEvent.KEYCODE_DEL)
            if (selection.known) predict(selection.first)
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
        val hasComposing = composingStart >= 0 && composingEnd >= 0 && composingStart != composingEnd
        val old = Range(oldStart, oldEnd)
        val expected = expectedSelections.indexOf(next)
        if (next == selection) {
            // A same-caret update can describe newer composing state than a
            // delayed cursor acknowledgment. Retire its prediction as well.
            if (Build.VERSION.SDK_INT < 34 && (old == next || expected >= 0)) {
                reportedComposing = hasComposing
            }
            if (expected >= 0) expectedSelections.removeAt(expected)
            // This may also be a legitimate return to the original caret after the
            // editor briefly selected text without notifying us on the way there.
            updateCaretForRetry(next)
            return false
        }
        // A late callback can report an earlier deletion or direct commit. If the
        // editor exposes a live offset, a real move back to that position still wins.
        if (old != selection || expected >= 0) {
            val actual = activeConnection()?.let(::readSelection)
            val stalePrediction = expected >= 0 && old != selection
            val staleComposingUpdate = Build.VERSION.SDK_INT < 34 && selection.known && old == next
            if ((actual != null && actual != next) || (actual == null && (stalePrediction || staleComposingUpdate))) {
                if (expected >= 0) expectedSelections.removeAt(expected)
                return false
            }
        }
        if (Build.VERSION.SDK_INT < 34) reportedComposing = hasComposing
        selection = next
        expectedSelections.clear()
        if (next.known && next.start != next.end && composingOnKeyboard && !insertedSegment) {
            waitingForCaret = true
        }
        if (!waitingForCaret) return true
        updateCaretForRetry(next)
        return false
    }

    private fun updateCaretForRetry(next: Range) {
        if (waitingForCaret && next.known && next.start == next.end) {
            waitingForCaret = false
            startComposition()
        }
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
