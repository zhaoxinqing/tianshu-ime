package org.zacard.migalaime.app

import android.os.Build
import android.text.InputType
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import org.zacard.migalaime.spi.MixedPosition
import org.zacard.migalaime.spi.EditKind
import org.zacard.migalaime.spi.Panels

// A Unicode decimal digit (Nd) can span two UTF-16 code units.
internal fun CharSequence.endsWithDecimalDigit(): Boolean =
    isNotEmpty() && Character.isDigit(Character.codePointBefore(this, length))

internal data class EditorRoute(
    val panel: String,
    val privateInput: Boolean,
    val action: Int,
    val noPersonalizedLearning: Boolean = privateInput,
    val customActionId: Int = 0,
    val customActionLabel: String? = null,
) {
    val allowChinese: Boolean get() = panel == Panels.Chinese && !privateInput
    val allowEnglishSuggestions: Boolean get() = !privateInput && panel != Panels.Number
    val allowLearning: Boolean get() = !privateInput && !noPersonalizedLearning
    val enterLabel: String get() = customActionLabel ?: when (action) {
        EditorInfo.IME_ACTION_SEARCH -> "搜索"
        EditorInfo.IME_ACTION_SEND -> "发送"
        EditorInfo.IME_ACTION_GO -> "前往"
        EditorInfo.IME_ACTION_NEXT -> "下一项"
        EditorInfo.IME_ACTION_DONE -> "完成"
        EditorInfo.IME_ACTION_PREVIOUS -> "上一项"
        else -> "换行"
    }

    companion object {
        fun from(info: EditorInfo): EditorRoute {
            val type = info.inputType and InputType.TYPE_MASK_CLASS
            val variation = info.inputType and InputType.TYPE_MASK_VARIATION
            val numeric = type == InputType.TYPE_CLASS_NUMBER || type == InputType.TYPE_CLASS_PHONE || type == InputType.TYPE_CLASS_DATETIME
            val password = when (type) {
                InputType.TYPE_CLASS_TEXT -> variation in setOf(
                    InputType.TYPE_TEXT_VARIATION_PASSWORD,
                    InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
                    InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
                )
                InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
                else -> false
            }
            val address = type == InputType.TYPE_CLASS_TEXT && variation in setOf(
                InputType.TYPE_TEXT_VARIATION_URI,
                InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS,
                InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS,
            )
            val panel = when {
                numeric -> Panels.Number
                password || address -> Panels.English
                else -> Panels.Chinese
            }
            val noEnterAction = info.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0
            val action = if (noEnterAction) EditorInfo.IME_ACTION_NONE else info.imeOptions and EditorInfo.IME_MASK_ACTION
            val customLabel = if (noEnterAction) null else info.actionLabel?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 6 }
            val customId = if (customLabel != null) info.actionId else 0
            val noLearning = password || (info.imeOptions and EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING != 0)
            return EditorRoute(
                panel,
                privateInput = password,
                action = action,
                noPersonalizedLearning = noLearning,
                customActionId = customId,
                customActionLabel = customLabel,
            )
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
    // Each confirmed write links its exact pre/post positions. Pending gestures
    // share a chain only while all earlier writes are contiguous in this editor.
    private class WriteChain(var current: EditorContext?)
    private var writes = WriteChain(null)
    private var allSegmentsConfirmed = true
    private data class PendingReadback(
        val from: Range,
        val expected: EditorContext,
        val window: Int,
        val onConfirmed: () -> Unit,
    )
    private var pendingReadback: PendingReadback? = null
    private val expectedSelections = ArrayDeque<Range>()

    fun matches(input: InputConnection?): Boolean = input != null && input === connectionIdentity
    fun isCurrent(): Boolean = activeConnection() != null
    private fun activeConnection(): InputConnection? = if (detached) null else connection()?.takeIf(::matches)

    fun detach() {
        detached = true
        pendingReadback = null
    }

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
        Dispatched, Unconfirmed, Confirmed, Truncated,
    }

    fun readLeftContext(): String? {
        if (route.privateInput) return null
        val input = activeConnection() ?: return null
        return tryReadContext(input, CONTEXT, selection)?.before
    }

    // An explicit candidate tap can replace an existing selection, including on
    // legacy hosts without callbacks. Bind the range at the start of that tap.
    fun captureCandidatePosition(): () -> Boolean {
        val initial = activeConnection()?.let { tryReadContext(it, CONTEXT, selection) }
        return {
            val current = activeConnection()?.let { tryReadContext(it, CONTEXT, selection) }
            isCurrent() && (initial == null || current == null || current == initial)
        }
    }

    private inner class GesturePosition(private val chain: WriteChain) : MixedPosition {
        override fun isCurrent(): Boolean {
            val input = activeConnection() ?: return false
            return matchesPosition(tryReadContext(input, CONTEXT, selection))
        }

        fun matchesPosition(actual: EditorContext?): Boolean =
            this@EditorActionBridge.isCurrent() && writes === chain && actual?.anchor() == chain.current
    }

    fun captureMixedPosition(): MixedPosition {
        val origin = activeConnection()?.let { tryReadContext(it, CONTEXT, selection) }
        if (writes.current != origin) writes = WriteChain(origin)
        return GesturePosition(writes)
    }

    // The unconfirmed composition is owned entirely by the keyboard.
    fun startComposition() {
        pendingReadback = null
        if (!route.privateInput) {
            composingOnKeyboard = true
            val token = revision
            val context = activeConnection()?.let { tryReadContext(it, CONTEXT, selection) }
            if (token == revision && isCurrent()) {
                compositionAnchor = context
                if (!selection.known && context?.absolute == true) predict(context.selection)
            }
        }
    }

    fun discardComposition() {
        revision++
        composingOnKeyboard = false
        compositionAnchor = null
        allSegmentsConfirmed = true
    }

    fun commitCandidate(value: String, onConfirmed: (() -> Unit)? = null): CommitResult =
        insertUnicode(value, checkAnchor = true, onConfirmed = onConfirmed)

    fun commitMixed(value: String, position: MixedPosition?, onConfirmed: (() -> Unit)? = null) =
        insertUnicode(value, checkAnchor = true, detectTruncation = true, position = position, onConfirmed = onConfirmed)

    private fun insertUnicode(
        value: String,
        checkAnchor: Boolean,
        cursorInsidePair: Boolean = false,
        detectTruncation: Boolean = false,
        position: MixedPosition? = null,
        onConfirmed: (() -> Unit)? = null,
    ): CommitResult {
        pendingReadback = null
        if (route.privateInput) return CommitResult.Blocked
        val input = activeConnection() ?: return CommitResult.Blocked
        val token = revision
        val cached = selection
        val window = CONTEXT + value.length
        val before = tryReadContext(input, window, cached)
        if (!isCurrent() || token != revision) return CommitResult.Blocked

        // The very same read supplies both the gesture check and replaceText range.
        if (position != null && (position !is GesturePosition || !position.matchesPosition(before))) {
            return CommitResult.ContextChanged
        }
        val range = before?.selection ?: cached
        val hasSelection = before?.selected == true || (cached.known && cached.start != cached.end)
        // Guard against splitting a UTF-16 emoji surrogate pair.
        if (before?.splitsSurrogate == true) return CommitResult.SelectionRequired
        // Guard against silently inserting a stale candidate after the app rewrote surrounding text at the same caret.
        if (checkAnchor && (!hasSelection || detectTruncation)) {
            val anchor = compositionAnchor
            if (anchor != null && before != null && before.anchor() != anchor) return CommitResult.ContextChanged
        }
        val modern = Build.VERSION.SDK_INT >= 34
        val explicitRange = modern && !hasSelection && before?.absolute == true
        if (!explicitRange && !hasSelection && reportedComposing) return CommitResult.EditorComposing

        val sent = try {
            // Use replaceText when an exact API 34+ caret is known and no selection is active;
            // otherwise use standard commitText (which naturally replaces active selections and
            // works cleanly on WebView, Chromium, Flutter, WeChat, and custom editors).
            if (explicitRange) {
                input.replaceText(range.start, range.start, value, 1, null)
            } else {
                input.commitText(value, 1)
            }
        } catch (error: RuntimeException) {
            LocalEventLog.record(LocalEventLog.Event.Write, error)
            return CommitResult.Unconfirmed
        }
        if (!sent) return CommitResult.Blocked
        if (!isCurrent() || token != revision) return CommitResult.Dispatched

        val expectedStart = if (range.known) range.first + value.length else -1
        val expected = Range(expectedStart, expectedStart)
        val after = tryReadContext(input, window, expected)
        val confirmed = before != null && after != null && !after.selected &&
            (!range.known || after.selection == expected) &&
            after.before == (before.before + value).takeLast(window) &&
            after.after == before.after &&
            isCurrent() && token == revision

        if (detectTruncation && !confirmed && before != null && after != null && !after.selected &&
            after.after == before.after && isCurrent() && token == revision && after.before != before.before) {
            val count = (1 until value.length).firstOrNull {
                after.before == (before.before + value.take(it)).takeLast(window) &&
                    (!after.absolute || !range.known || after.selection.start == range.first + it)
            }
            if (count != null) {
                if (range.known) predict(Range(range.first + count, range.first + count))
                writes = WriteChain(after.anchor().copy(selection = selection))
                return CommitResult.Truncated
            }
        }
        if (after?.absolute == true && isCurrent() && token == revision) {
            predict(after.selection)
        } else if (expected.known && isCurrent() && token == revision) {
            predict(expected)
        }
        // With no context on either side, queued gestures are relative to the
        // same connection. Preserve their identity without confirming a write.
        // A selection callback or newly readable context invalidates them.
        val relativeOnly = before == null && after == null && writes.current == null
        if (confirmed && writes.current == before?.anchor()) {
            writes.current = after?.anchor()
        } else if (!relativeOnly) {
            writes = WriteChain(after?.anchor())
        }
        if (checkAnchor) {
            compositionAnchor = after?.anchor()
            if (allSegmentsConfirmed && before != null && onConfirmed != null) {
                confirmLearning(before, after, expected, (before.before + value).takeLast(window), window, confirmed, onConfirmed)
            }
            allSegmentsConfirmed = allSegmentsConfirmed && confirmed
        }
        if (cursorInsidePair) moveCursorBy(-1)

        // Confirmed means synchronous readback verified the exact insertion (safe to learn).
        // Dispatched means commitText/replaceText succeeded on an async, null-readback, or filtering
        // editor — do NOT spam error toasts or roll back the user's input.
        return if (confirmed) CommitResult.Confirmed else CommitResult.Dispatched
    }

    private fun confirmLearning(
        before: EditorContext,
        after: EditorContext?,
        expected: Range,
        left: String,
        window: Int,
        confirmed: Boolean,
        onConfirmed: () -> Unit,
    ) {
        if (!route.allowLearning) return
        if (confirmed) {
            onConfirmed()
            return
        }
        // Only an unchanged or unreadable immediate snapshot can be pending.
        // Any filter, partial write or intervening edit invalidates the receipt.
        if (!before.selection.known || before.selected || before.selection == expected) return
        if (after != null && (after.before != before.before || after.after != before.after || after.selected ||
                (after.absolute && after.selection != before.selection))) return
        pendingReadback = PendingReadback(before.selection, before.copy(before = left, selection = expected), window, onConfirmed)
    }

    private fun tryReadContext(input: InputConnection, beforeLength: Int, fallback: Range): EditorContext? {
        if (route.privateInput) return null
        return try {
            readContext(input, beforeLength, fallback)
        } catch (error: RuntimeException) {
            LocalEventLog.record(LocalEventLog.Event.Read, error)
            null
        }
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
                return EditorContext(
                    text.subSequence(maxOf(0, start - beforeLength), start).toString(),
                    text.subSequence(end, end + minOf(CONTEXT, text.length - end)).toString(),
                    range,
                    absolute,
                    selected = start != end,
                )
            }
        }
        val selected = input.getSelectedText(0)
        val before = input.getTextBeforeCursor(beforeLength, 0)?.takeLast(beforeLength)?.toString() ?: return null
        val after = input.getTextAfterCursor(CONTEXT, 0)?.take(CONTEXT)?.toString() ?: return null
        return EditorContext(before, after, fallback, absolute = false, selected = !selected.isNullOrEmpty())
    }

    fun updateSelection(start: Int, end: Int) { selection = Range(start, end) }

    fun commit(value: String, cursorInsidePair: Boolean = false, dictated: Boolean = false): CommitResult {
        pendingReadback = null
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
        pendingReadback = null
        val input = activeConnection() ?: return
        if (route.privateInput) {
            sendKey(input, KeyEvent.KEYCODE_DEL)
            return
        }
        val caret = selection
        fun delegateDelete() {
            if (!isCurrent() || selection != caret) return
            sendKey(input, KeyEvent.KEYCODE_DEL)
        }
        fun read(block: () -> CharSequence?): CharSequence? = try {
            block()
        } catch (error: RuntimeException) {
            LocalEventLog.record(LocalEventLog.Event.Backspace, error)
            null
        }
        // EditText normally returns null at a collapsed caret. A known range
        // with unreadable contents must be left to the host's own DEL handling.
        val selected = read {
            input.getSelectedText(0) ?: if (caret.known && caret.start != caret.end) null else ""
        } ?: return delegateDelete()
        val before = read { input.getTextBeforeCursor(2, 0) } ?: return delegateDelete()
        val after = read { input.getTextAfterCursor(1, 0) } ?: return delegateDelete()
        // Only a verified contiguous deletion may advance a pending choice.
        val chain = writes
        val origin = chain.current?.let { tryReadContext(input, CONTEXT + 2, caret) }
        if (!isCurrent() || selection != caret) return
        val bisectsPair = before.lastOrNull()?.isHighSurrogate() == true && after.firstOrNull()?.isLowSurrogate() == true
        if (selected.isNotEmpty()) {
            val left = before.lastOrNull()?.isHighSurrogate() == true && selected.first().isLowSurrogate()
            val right = selected.last().isHighSurrogate() && after.firstOrNull()?.isLowSurrogate() == true
            if ((left || right) && !expandSelection(input, if (left) 1 else 0, if (right) 1 else 0)) return
            sendKey(input, KeyEvent.KEYCODE_DEL)
            if (selection.known) predict(selection.first)
            return
        }
        if (bisectsPair) {
            if (input.deleteSurroundingText(1, 1)) predictDeletion(1)
            return
        }
        val last = before.lastOrNull()
        val units = when {
            last?.isLowSurrogate() == true && before.getOrNull(before.length - 2)?.isHighSurrogate() == true -> 2
            last != null && !last.isSurrogate() -> 1
            else -> null
        }
        val deleted = input.deleteSurroundingTextInCodePoints(1, 0) ||
            (units != null && input.deleteSurroundingText(units, 0))
        if (!deleted || units == null) return
        predictDeletion(units)
        if (origin != null && !origin.selected && origin.anchor() == chain.current && writes === chain) {
            val current = tryReadContext(input, CONTEXT, selection)
            val expected = origin.copy(before = origin.before.dropLast(units), selection = selection).anchor()
            if (current == expected) chain.current = current
        }
    }

    private fun predictDeletion(units: Int) {
        if (selection.known) predict((selection.first - units).coerceAtLeast(0))
    }

    // Keep the gesture bound to its DOWN position. A legacy extracted-text
    // snapshot can provide absolute selection even when callbacks are late.
    private fun dragContext(input: InputConnection): EditorContext? {
        val window = 256
        if (Build.VERSION.SDK_INT >= 31) {
            val around = input.getSurroundingText(window, window, 0)
            if (around != null && around.offset >= 0) {
                val first = minOf(around.selectionStart, around.selectionEnd)
                val last = maxOf(around.selectionStart, around.selectionEnd)
                if (first < 0 || last > around.text.length || last > Int.MAX_VALUE - around.offset) return null
                return EditorContext(around.text.subSequence(maxOf(0, first - window), first).toString(),
                    around.text.subSequence(last, last + minOf(window, around.text.length - last)).toString(),
                    Range(first + around.offset, last + around.offset), true)
            }
        }
        val request = android.view.inputmethod.ExtractedTextRequest().apply { hintMaxChars = window * 2 }
        val extracted = input.getExtractedText(request, 0) ?: return null
        val text = extracted.text ?: return null
        val first = minOf(extracted.selectionStart, extracted.selectionEnd)
        val last = maxOf(extracted.selectionStart, extracted.selectionEnd)
        if (first < 0 || last > text.length || extracted.startOffset !in 0..(Int.MAX_VALUE - last)) return null
        return EditorContext(text.subSequence(maxOf(0, first - window), first).toString(),
            text.subSequence(last, last + minOf(window, text.length - last)).toString(),
            Range(first + extracted.startOffset, last + extracted.startOffset), true)
    }

    fun beginCursorDrag(): ((Int) -> Boolean)? {
        pendingReadback = null
        if (route.privateInput || composingOnKeyboard || reportedComposing) return null
        val input = activeConnection() ?: return null
        var expected = try { dragContext(input) } catch (_: RuntimeException) { null } ?: return null
        val boundaries = android.icu.text.BreakIterator.getCharacterInstance(java.util.Locale.ROOT)
        return move@{ delta ->
            if (!isCurrent() || reportedComposing || composingOnKeyboard) return@move false
            try {
                val current = dragContext(input) ?: return@move false
                if (expected != current || !isCurrent()) return@move false
                val left = delta < 0
                val range = current.selection
                val text = if (left) current.before else current.after
                boundaries.setText(text)
                var local = if (left) boundaries.last() else boundaries.first()
                val steps = kotlin.math.abs(delta.coerceIn(-128, 128)) - if (current.selected) 1 else 0
                repeat(steps.coerceAtLeast(0)) {
                    val next = if (left) boundaries.previous() else boundaries.next()
                    if (next != android.icu.text.BreakIterator.DONE) local = next
                }
                // Never land on an ambiguous clipped edge of a long cluster.
                if (text.length == 256 && local == (if (left) 0 else text.length)) return@move false
                val target = if (left) range.first - (text.length - local) else range.last + local
                if (target < 0) return@move false
                if (!current.selected && target == range.first) return@move true
                val previous = selection
                predict(target) // callbacks can be synchronous
                if (!input.setSelection(target, target) || !isCurrent()) {
                    selection = previous
                    expectedSelections.remove(Range(target, target))
                    return@move false
                }
                writes = WriteChain(null)
                expected = dragContext(input) ?: return@move false
                expected.selection == Range(target, target) && isCurrent()
            } catch (_: RuntimeException) {
                false
            }
        }
    }

    fun moveCursorBy(delta: Int) {
        pendingReadback = null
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

    fun selectionChanged(
        oldStart: Int,
        oldEnd: Int,
        start: Int,
        end: Int,
        composingStart: Int,
        composingEnd: Int,
        activeKeyboardSession: Boolean = false,
    ): Boolean {
        val next = Range(start, end)
        if (route.privateInput) {
            selection = next
            return false
        }
        val hasComposing = composingStart >= 0 && composingEnd >= 0 && composingStart != composingEnd
        val old = Range(oldStart, oldEnd)
        val pending = pendingReadback
        pendingReadback = null
        if (pending != null && !hasComposing && old == pending.from && next == pending.expected.selection) {
            val actual = activeConnection()?.let { tryReadContext(it, pending.window, next) }
            if (actual == pending.expected && isCurrent()) {
                predict(next)
                pending.onConfirmed()
            }
        }
        val expected = expectedSelections.indexOf(next)
        if (next == selection) {
            if (old == next || expected >= 0) {
                reportedComposing = hasComposing
            }
            if (expected >= 0) expectedSelections.removeAt(expected)
            return false
        }
        if (old != selection || expected >= 0) {
            val actual = try {
                activeConnection()?.let { input ->
                    readSelection(input) ?: if (expected >= 0 && Build.VERSION.SDK_INT < 31) {
                        // A round trip (5→4→5) can report 5→4 after the next key.
                        // Only suppress it if the host still confirms another caret.
                        dragContext(input)?.selection
                    } else null
                }
            } catch (_: RuntimeException) { null }
            val stalePrediction = expected >= 0 && old != selection
            val staleComposingUpdate = selection.known && old == next
            if ((actual != null && actual != next) || (actual == null && (stalePrediction || staleComposingUpdate))) {
                if (expected >= 0) expectedSelections.removeAt(expected)
                return false
            }
        }
        reportedComposing = hasComposing
        selection = next
        writes = WriteChain(null)
        expectedSelections.clear()
        return composingOnKeyboard || activeKeyboardSession
    }

    fun readEnglishWordBeforeCursor(maxLen: Int = 32): String {
        if (route.privateInput) return ""
        val input = activeConnection() ?: return ""
        val ctx = tryReadContext(input, maxLen + 2, selection) ?: return ""
        if (ctx.selected) return ""
        val before = ctx.before
        var idx = before.length
        while (idx > 0) {
            val ch = before[idx - 1]
            if (ch in 'a'..'z' || ch in 'A'..'Z' || ch == '\'') {
                idx--
            } else {
                break
            }
        }
        while (idx < before.length && before[idx] == '\'') idx++
        if (idx >= before.length) return ""
        if (idx > 0) {
            val prev = before[idx - 1]
            if (prev.isDigit() || prev == '_') return ""
        }
        val word = before.substring(idx)
        return if (word.length <= maxLen && word.any { it in 'a'..'z' || it in 'A'..'Z' }) word else ""
    }

    fun replaceEnglishPrefix(expectedPrefix: String, replacement: String, onConfirmed: (() -> Unit)? = null): CommitResult {
        pendingReadback = null
        if (route.privateInput || expectedPrefix.isEmpty() || replacement.isEmpty()) return CommitResult.Blocked
        val input = activeConnection() ?: return CommitResult.Blocked
        val token = revision
        val cached = selection
        val window = CONTEXT + maxOf(expectedPrefix.length, replacement.length)
        val before = tryReadContext(input, window, cached) ?: return CommitResult.ContextChanged
        if (!isCurrent() || token != revision) return CommitResult.Blocked
        val range = before.selection
        if (before.selected || (cached.known && cached.start != cached.end)) return CommitResult.SelectionRequired
        if (reportedComposing) return CommitResult.EditorComposing
        if (!before.before.endsWith(expectedPrefix) || (range.known && range.first < expectedPrefix.length)) {
            return CommitResult.ContextChanged
        }
        if (expectedPrefix == replacement) {
            if (route.allowLearning) onConfirmed?.invoke()
            return CommitResult.Confirmed
        }

        // Exact completions only append. A correction needs a verified range:
        // commitText replaces a selection in one edit, including on pre-34 hosts.
        val append = replacement.startsWith(expectedPrefix)
        val start = range.first - expectedPrefix.length
        val sent = try {
            if (append) {
                val suffix = replacement.drop(expectedPrefix.length)
                if (Build.VERSION.SDK_INT >= 34 && before.absolute) {
                    input.replaceText(range.first, range.first, suffix, 1, null)
                } else {
                    if (!input.finishComposingText() || !isCurrent() || token != revision ||
                        tryReadContext(input, window, cached) != before) return CommitResult.ContextChanged
                    input.commitText(suffix, 1)
                }
            } else {
                val live = dragContext(input) ?: return CommitResult.ContextChanged
                if (!range.known || live.selection != range || !live.before.endsWith(expectedPrefix) ||
                    !isCurrent() || token != revision) return CommitResult.ContextChanged
                input.beginBatchEdit()
                try {
                    if (!input.finishComposingText() || !isCurrent() || token != revision ||
                        dragContext(input) != live || !input.setSelection(start, range.first)) return CommitResult.Blocked
                    val selected = dragContext(input)
                    if (selected?.selection != Range(start, range.first) ||
                        input.getSelectedText(0)?.toString() != expectedPrefix || !isCurrent() || token != revision) {
                        return CommitResult.ContextChanged
                    }
                    val accepted = input.commitText(replacement, 1)
                    // A framework InputFilter may replace a selection with an empty
                    // string even when commitText returns true. Restore only after
                    // reading back the exact deletion at the original absolute range.
                    val actual = dragContext(input)
                    if (actual != null && actual.selection == Range(start, start) &&
                        actual.before.takeLast(live.before.length - expectedPrefix.length) == live.before.dropLast(expectedPrefix.length) &&
                        actual.after == live.after && isCurrent() && token == revision) {
                        input.commitText(expectedPrefix, 1)
                        return CommitResult.Unconfirmed
                    }
                    accepted
                } finally {
                    // A rejecting host can leave the prefix selected. Collapse only that exact selection.
                    try {
                        if (isCurrent() && token == revision && dragContext(input)?.selection == Range(start, range.first) &&
                            input.getSelectedText(0)?.toString() == expectedPrefix) {
                            input.setSelection(range.first, range.first)
                        }
                    } finally {
                        input.endBatchEdit()
                    }
                }
            }
        } catch (error: RuntimeException) {
            LocalEventLog.record(LocalEventLog.Event.Completion, error)
            return CommitResult.Unconfirmed
        }
        if (!sent) return CommitResult.Blocked
        if (!isCurrent() || token != revision) return CommitResult.Dispatched
        val expectedEnd = if (range.known) start + replacement.length else -1
        val expected = Range(expectedEnd, expectedEnd)
        val after = tryReadContext(input, window, expected)
        val left = (before.before.dropLast(expectedPrefix.length) + replacement).takeLast(window)
        val confirmed = after != null && !after.selected && (!range.known || after.selection == expected) &&
            after.before == left &&
            after.after == before.after && isCurrent() && token == revision
        if (isCurrent() && token == revision) {
            if (after?.absolute == true) predict(after.selection) else if (expected.known) predict(expected)
            if (onConfirmed != null) confirmLearning(before, after, expected, left, window, confirmed, onConfirmed)
        }
        return if (confirmed) CommitResult.Confirmed else CommitResult.Dispatched
    }

    private fun readSelection(input: InputConnection): Range? {
        if (Build.VERSION.SDK_INT < 31 || route.privateInput) return null
        val around = input.getSurroundingText(0, 0, 0) ?: return null
        if (around.offset < 0 || around.selectionStart < 0 || around.selectionEnd < 0) return null
        return Range(around.offset + around.selectionStart, around.offset + around.selectionEnd)
    }

    fun enter() {
        pendingReadback = null
        val input = activeConnection() ?: return
        if (route.customActionLabel != null && route.customActionId != 0 && input.performEditorAction(route.customActionId)) {
            return
        }
        if (route.action == EditorInfo.IME_ACTION_NONE || route.action == EditorInfo.IME_ACTION_UNSPECIFIED || !input.performEditorAction(route.action)) {
            commit("\n")
        }
    }

    fun endsWithDecimalDigit(): Boolean {
        if (route.privateInput) return false
        return try {
            activeConnection()?.getTextBeforeCursor(2, 0)?.endsWithDecimalDigit() == true
        } catch (_: RuntimeException) {
            false
        }
    }

    fun performEdit(kind: EditKind) {
        pendingReadback = null
        val input = activeConnection() ?: return
        when (kind) {
            EditKind.Left -> moveCursorBy(-1)
            EditKind.Right -> moveCursorBy(1)
            EditKind.Up -> sendKey(input, KeyEvent.KEYCODE_DPAD_UP)
            EditKind.Down -> sendKey(input, KeyEvent.KEYCODE_DPAD_DOWN)
            EditKind.LineStart -> sendKey(input, KeyEvent.KEYCODE_MOVE_HOME)
            EditKind.LineEnd -> sendKey(input, KeyEvent.KEYCODE_MOVE_END)
            EditKind.SelectAll -> input.performContextMenuAction(android.R.id.selectAll)
            EditKind.Copy -> input.performContextMenuAction(android.R.id.copy)
            EditKind.Cut -> input.performContextMenuAction(android.R.id.cut)
            EditKind.Paste -> input.performContextMenuAction(android.R.id.paste)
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
