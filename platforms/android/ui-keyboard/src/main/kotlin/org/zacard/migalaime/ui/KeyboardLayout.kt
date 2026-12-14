package org.zacard.migalaime.ui

import android.graphics.RectF
import org.json.JSONObject
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.EditKind
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.OneHandedMode
import org.zacard.migalaime.spi.Panels
import org.zacard.migalaime.spi.UtilityKind

internal enum class Gesture { Tap, Backspace, Cursor, SideScroll, StripScroll, GridScroll }
internal enum class Shift { Lower, Once, Caps }

internal data class Key(
    val label: String,
    val bounds: RectF,
    val action: KeyboardAction? = null,
    val secondaryAction: KeyboardAction? = null,
    val hint: String = "",
    val activeFinals: Set<String> = emptySet(),
    val cornerHint: String = "",
    val gesture: Gesture = Gesture.Tap,
    val control: String = "",
    val accent: Boolean = false,
    val plain: Boolean = false,
    val mutedText: Boolean = false,
    val typoHighlight: Boolean = false,
    val clip: RectF? = null,
)

const val KEYBOARD_HEADER_DP = 50
const val KEYBOARD_BODY_DP = 216
private const val PREEDIT_DP = 14

internal data class StrokeFilter(val strokes: List<Int> = emptyList()) {
    val active: Boolean get() = strokes.isNotEmpty()

    fun afterControl(control: String, syllables: Int): StrokeFilter = when (control) {
        "stroke_undo" -> StrokeFilter(strokes.dropLast(1))
        "stroke_clear", "stroke_clear_empty" -> StrokeFilter()
        else -> {
            val stroke = control.takeIf { it.startsWith("stroke:") }?.substringAfter(":")?.toIntOrNull()
            if (stroke != null && stroke in 1..5 && strokes.size < syllables) StrokeFilter(strokes + stroke) else this
        }
    }
}

internal fun Composition.supportsStrokeFilter(mode: ChineseInputMode): Boolean =
    syllableCount > 0 && ((mode == ChineseInputMode.T9Shuangpin && digits.size >= 2 && digits.size % 2 == 0) ||
        (mode.isShuangpin14 && preedit.count { it != '\'' } == syllableCount * 2))

internal class KeyboardLayout(
    private val dp: Float,
    private val expandedCandidateWidth: (String, Boolean) -> Float,
    private val expandedCandidateHeight: (String, Boolean, Float) -> Float,
    private val candidateStrokes: (String, Int) -> Int,
) {
    private val keys = mutableListOf<Key>()
    private var hintMode: ChineseInputMode? = null
    private var qwertyHints = JSONObject()
    val headerHeight = KEYBOARD_HEADER_DP * dp
    val preeditHeight = PREEDIT_DP * dp
    var sideLimit = 0f
        private set
    var stripLimit = 0f
        private set
    var gridLimit = 0f
        private set
    private var strokeCandidates: List<Candidate>? = null
    private var strokeQuery: Pair<StrokeFilter, Int>? = null
    private var strokeIndices = emptyList<Int>()

    private val t9Labels = listOf("1", "2 abc", "3 def", "4 ghi", "5 jkl", "6 mno", "7 pqrs", "8 tuv", "9 wxyz")
    private val t9QuanpinHints = listOf("分词", "", "", "", "", "", "", "", "")
    private val shuangpinHints = listOf(
        "ong ou ing",
        "零 iang ai",
        "üe er en",
        "ia uang ie",
        "ang an",
        "in uo iong ui",
        "ao uan",
        "un iu eng ü ei",
        "ian ua uai iao",
    )
    private val initialsByDigit = listOf("", "", "零 b c", "d f ch", "g h r", "j k l", "m n", "p q s", "t zh sh", "w x y z")
    private val cornerHints = mapOf(3 to "ch", 4 to "r", 8 to "zh sh")
    private val cornerInitials = setOf("r", "zh", "ch", "sh")
    private val hiddenFinals = setOf("a", "e", "i", "o", "u")
    private val t9StandardLetters = listOf("", "", "abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz")
    private val punctuation = "， 。 ？ ！ 、 ： ； … ～ “ ” @".split(' ')
    private val fallbackFourPunct = listOf("，", "。", "？", "！")
    private val math = "+ − * / = % ¥ $ : #".split(' ')
    private val qwertyRowSecondary = listOf(
        listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0"),
        listOf("@", "#", "¥", "%", "&", "-", "+", "（", "）"),
        listOf("*", "“", "’", "：", "；", "！", "？"),
    )
    private val enRowSecondary = listOf(
        listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0"),
        listOf("@", "#", "$", "%", "&", "-", "+", "(", ")"),
        listOf("*", "\"", "'", ":", ";", "!", "?"),
    )
    internal val symbolTabs = listOf("中文常用", "英文半角", "成对括号", "数字序号")
    private val symbols = listOf(
        punctuation + "（ ） 《 》 「 」 · — 【 】 〈 〉 ￥".split(' '),
        ", . ? ! : ; ' \" / \\ - _ + = @ # $ % & * ~ ` ^ | < >".split(' '),
        "“” ‘’ （） 《》 「」 『』 【】 〈〉 () [] {} <>".split(' '),
        "① ② ③ ④ ⑤ ⑥ ⑦ ⑧ ⑨ ⑩ Ⅰ Ⅱ Ⅲ Ⅳ Ⅴ Ⅵ Ⅶ Ⅷ Ⅸ Ⅹ ¹ ² ³ ⁴".split(' '),
    )

    fun modeMenu(anchor: RectF, area: RectF, mode: ChineseInputMode): List<Key> {
        val modes = listOf(ChineseInputMode.T9Quanpin, ChineseInputMode.T9Shuangpin,
            ChineseInputMode.FourteenQuanpin, ChineseInputMode.QwertyQuanpin) +
            ChineseInputMode.entries.filter { it.isShuangpin26 }.flatMap {
                listOf(ChineseInputMode.fromCode(it.nativeCode + 10), it)
            }
        val width = minOf(area.width(), 348 * dp)
        val left = (anchor.centerX() - width / 2).coerceIn(area.left, maxOf(area.left, area.right - width))
        val row = minOf(50 * dp, (area.bottom - anchor.bottom) / 4)
        return modes.mapIndexed { i, item ->
            val x = left + i % 4 * width / 4
            val y = anchor.bottom + i / 4 * row
            val label = when {
                item.isLetterShuangpin -> (if (item.isFourteen) "14键" else "26键") + "\n" + item.baseProfile.shortLabel
                item == ChineseInputMode.T9Shuangpin -> "九宫格\n天枢双拼"
                else -> item.displayName.replace("全拼", "\n全拼")
            }
            Key(label, RectF(x, y, x + width / 4, y + row), KeyboardAction.SetMode(item),
                control = "mode_choice", accent = mode == item)
        }
    }

    fun holdChoices(key: Key, area: RectF): List<Key> {
        val values = when (val action = key.action) {
            is KeyboardAction.Digit -> {
                val letters = t9StandardLetters[action.value]
                "${action.value}" + (if (action.value == 1) "0" else "") + letters + letters.uppercase()
            }
            is KeyboardAction.Pinyin -> {
                val letters = key.label.lowercase().filter { it in 'a'..'z' }
                val digits = letters.mapNotNull { letter ->
                    val column = "qwertyuiop".indexOf(letter)
                    if (column >= 0) qwertyRowSecondary[0][column]
                    else t9StandardLetters.indexOfFirst { letter in it }.takeIf { it > 0 }?.toString()
                }.distinct().joinToString("")
                val original = (key.secondaryAction as? KeyboardAction.Text)?.value.orEmpty()
                original + letters + letters.uppercase() + digits
            }
            else -> return emptyList()
        }.toList().distinct()
        val cell = minOf(41 * dp, area.width() / values.size)
        val left = (key.bounds.centerX() - cell * values.size / 2).coerceIn(area.left, maxOf(area.left, area.right - cell * values.size))
        val bottom = key.bounds.top - 3 * dp
        return values.mapIndexed { i, value ->
            Key(value.toString(), RectF(left + cell * i, bottom - 42 * dp, left + cell * (i + 1), bottom),
                KeyboardAction.Text(value.toString()))
        }
    }

    fun initials(digit: Int, state: KeyboardUiState): List<String> =
        (state.schemeHints?.digits?.getOrNull(digit)?.initials ?: initialsByDigit.getOrElse(digit) { "" })
            .split(' ').filter { it.isNotEmpty() }

    fun build(
        panel: String,
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        shift: Shift,
        symbolTab: Int,
        sideOffset: Float,
        stripOffset: Float,
        gridOffset: Float,
        strokeFilter: StrokeFilter = StrokeFilter(),
        candidateWidth: (String) -> Float,
    ): List<Key> {
        keys.clear()
        sideLimit = 0f
        stripLimit = 0f
        gridLimit = 0f
        if (!expanded || !strokeFilter.active || !Panels.isChinese(panel) ||
            !state.composition.supportsStrokeFilter(state.settings.chineseMode) || state.voiceStatus.isNotEmpty()) {
            strokeCandidates = null
            strokeQuery = null
            strokeIndices = emptyList()
        }

        val oneHanded = state.settings.oneHanded
        val useOneHanded = oneHanded != OneHandedMode.Off && width >= 260 * dp
        val activeWidth = if (useOneHanded) width * 0.82f else width
        val offsetX = if (useOneHanded && oneHanded == OneHandedMode.Right) width - activeWidth else 0f

        if (state.voiceStatus.isNotEmpty()) {
            voicePanel(activeWidth, height, state)
        } else {
            when (panel) {
                Panels.Chinese -> chinese(activeWidth, height, state, expanded, sideOffset, stripOffset, gridOffset, strokeFilter, candidateWidth)
                Panels.FullPinyin -> fullPinyin(activeWidth, height, state, expanded, shift, sideOffset, stripOffset, gridOffset, strokeFilter, candidateWidth)
                Panels.English -> english(activeWidth, height, state, expanded, shift, stripOffset, gridOffset, candidateWidth)
                Panels.Number -> number(activeWidth, height, state, sideOffset)
                Panels.Symbols -> symbols(activeWidth, height, state, symbolTab)
                Panels.Edit -> editPad(activeWidth, height)
                Panels.Phrases -> quickPhrases(activeWidth, height, state, gridOffset)
            }
        }

        if (offsetX != 0f) {
            for (i in keys.indices) {
                val k = keys[i]
                val shiftedBounds = RectF(k.bounds).apply { offset(offsetX, 0f) }
                val shiftedClip = k.clip?.let { RectF(it).apply { offset(offsetX, 0f) } }
                keys[i] = k.copy(bounds = shiftedBounds, clip = shiftedClip)
            }
        }
        if (useOneHanded) {
            val gutterLeft = if (oneHanded == OneHandedMode.Left) activeWidth else 0f
            val gutterRight = if (oneHanded == OneHandedMode.Left) width else offsetX
            keys += Key(
                if (oneHanded == OneHandedMode.Left) "⇥" else "⇤",
                RectF(gutterLeft, headerHeight, gutterRight, height),
                KeyboardAction.SetOneHanded(OneHandedMode.Off),
                control = "one_handed_expand",
                plain = true,
            )
        }
        return keys.toList()
    }

    private fun voicePanel(width: Float, height: Float, state: KeyboardUiState) {
        val btnH = (66 * dp).coerceAtMost(height * 0.34f)
        val btnBottom = (height - 14 * dp).coerceAtLeast(btnH)
        val btnTop = (btnBottom - btnH).coerceAtLeast(8 * dp)
        val pad = 10 * dp
        val cancelRight = width * 0.285f
        val primaryLeft = width * 0.30f
        val primaryRight = width * 0.70f
        val backLeft = width * 0.715f

        keys += Key(
            "取消",
            RectF(pad, btnTop, cancelRight, btnBottom),
            KeyboardAction.VoiceCancel,
            control = "voice_panel_cancel",
        )
        if (!state.privateInput) {
            keys += Key(
                "🎤",
                RectF(primaryLeft, btnTop, primaryRight, btnBottom),
                KeyboardAction.Voice,
                control = "voice_panel_primary",
                accent = true,
            )
        }
        keys += Key(
            "返回键盘",
            RectF(backLeft, btnTop, width - pad, btnBottom),
            if (state.voiceRecording) KeyboardAction.Voice else KeyboardAction.VoiceCancel,
            control = "voice_panel_back",
        )
    }

    private fun enterKey(state: KeyboardUiState, bounds: RectF = RectF(), composingConfirm: Boolean = false): Key {
        val label = if (composingConfirm && state.composition.active) "确定" else state.enterLabel
        return Key(label, bounds, KeyboardAction.Enter, accent = label != "换行")
    }

    private fun buildToolbar(width: Float, state: KeyboardUiState) {
        val padX = 5 * dp
        val iconW = 38 * dp
        val top = 4 * dp
        val bottom = headerHeight - 4 * dp

        var leftCursor = padX
        keys += Key("⚙", RectF(leftCursor, top, leftCursor + iconW, bottom), KeyboardAction.OpenSettings, plain = true)
        leftCursor += iconW + 2 * dp

        if (state.allowChinese && !state.privateInput) {
            // Pure vector mode icon in status bar (internal label kept for test lookup compatibility)
            keys += Key(
                "${state.settings.chineseMode.shortLabel} ▾",
                RectF(leftCursor, top, leftCursor + iconW, bottom),
                control = "mode_icon",
                plain = true,
            )
            leftCursor += iconW + 4 * dp
        }

        // Right cluster: [Phrases] [Edit Cursor] [One-Handed] [Mic] [Dismiss]
        var rightCursor = width - padX
        keys += Key("⌄", RectF(rightCursor - iconW, top, rightCursor, bottom), KeyboardAction.DismissKeyboard, plain = true)
        rightCursor -= iconW + 1 * dp

        if (!state.privateInput) {
            keys += Key("🎤", RectF(rightCursor - iconW, top, rightCursor, bottom), KeyboardAction.Voice, plain = true)
            rightCursor -= iconW + 1 * dp
        }

        if (rightCursor - leftCursor >= iconW * 3 + 6 * dp) {
            keys += Key(
                "单手",
                RectF(rightCursor - iconW, top, rightCursor, bottom),
                KeyboardAction.SetOneHanded(state.settings.oneHanded.next()),
                control = "tool_one_handed",
                plain = true,
                accent = state.settings.oneHanded != OneHandedMode.Off,
            )
            rightCursor -= iconW + 1 * dp
        }
        if (rightCursor - leftCursor >= iconW * 2 + 4 * dp) {
            keys += Key(
                "编辑",
                RectF(rightCursor - iconW, top, rightCursor, bottom),
                KeyboardAction.Switch(Panels.Edit),
                control = "tool_edit",
                plain = true,
            )
            rightCursor -= iconW + 1 * dp
        }
        if (!state.privateInput && rightCursor - leftCursor >= iconW + 4 * dp) {
            keys += Key(
                "短语",
                RectF(rightCursor - iconW, top, rightCursor, bottom),
                KeyboardAction.Switch(Panels.Phrases),
                control = "tool_phrases",
                plain = true,
            )
            rightCursor -= iconW + 4 * dp
        }

        // Clipboard quick-paste pill in center space if available and fits cleanly
        val clip = state.clipboardSuggestion
        if (!clip.isNullOrEmpty() && !state.privateInput && rightCursor - leftCursor >= 76 * dp) {
            val dismissW = 24 * dp
            val maxPillW = (rightCursor - leftCursor).coerceAtMost(160 * dp)
            val pillRight = leftCursor + maxPillW
            keys += Key(
                "粘贴: $clip",
                RectF(leftCursor, top + 3 * dp, pillRight - dismissW, bottom - 3 * dp),
                KeyboardAction.PasteClipboard,
                control = "clipboard_paste",
                plain = true,
                accent = true,
            )
            keys += Key(
                "×",
                RectF(pillRight - dismissW, top + 3 * dp, pillRight, bottom - 3 * dp),
                KeyboardAction.DismissClipboard,
                control = "clipboard_dismiss",
                plain = true,
                mutedText = true,
            )
        }
    }

    private fun buildChineseHeader(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        stripOffset: Float,
        gridOffset: Float,
        gridLeft: Float = 0f,
        strokeFilter: StrokeFilter? = null,
        candidateWidth: (String) -> Float,
    ): Boolean {
        if (state.voiceStatus.isNotEmpty()) {
            buildToolbar(width, state)
            return false
        }
        // Post-commit Next-Word Prediction bar (`自动联想词`) when idle after committing Chinese text
        if (!state.composition.active && state.composition.candidates.isEmpty()) {
            if (state.predictions.isEmpty()) {
                buildToolbar(width, state)
                return false
            }
            var stripLeft = 4 * dp
            if (state.allowChinese && !state.privateInput) {
                val iconW = 36 * dp
                keys += Key(
                    "${state.settings.chineseMode.shortLabel} ▾",
                    RectF(4 * dp, 3 * dp, 4 * dp + iconW, headerHeight - 3 * dp),
                    control = "mode_icon",
                    plain = true,
                )
                stripLeft = 6 * dp + iconW
            }
            val clearW = 36 * dp
            val stripRight = (width - clearW - 2 * dp).coerceAtLeast(stripLeft)
            val strip = RectF(stripLeft, 0f, stripRight, headerHeight)
            val widths = state.predictions.map { word ->
                candidateWidth(word).coerceIn(44 * dp, maxOf(44 * dp, stripRight - stripLeft))
            }
            stripLimit = (widths.sum() - (stripRight - stripLeft)).coerceAtLeast(0f)
            var left = stripLeft - stripOffset.coerceIn(0f, stripLimit)
            state.predictions.forEachIndexed { idx, word ->
                val right = left + widths[idx]
                if (right > stripLeft && left < stripRight) {
                    keys += Key(
                        word,
                        RectF(left, 0f, right, headerHeight),
                        KeyboardAction.SelectPrediction(word, state.predictionId),
                        gesture = Gesture.StripScroll,
                        accent = idx == 0,
                        plain = true,
                        clip = strip,
                    )
                }
                left = right
            }
            keys += Key(
                "×",
                RectF(stripRight, 0f, width, headerHeight),
                KeyboardAction.DismissPredictions(state.predictionId),
                control = "clear_predictions",
                plain = true,
                mutedText = true,
            )
            return false
        }
        // The 14-key reading toggle occupies only the leading end of the preedit strip.
        val menuWidth = if (state.allowChinese && !state.privateInput) 36 * dp else 0f
        if (menuWidth > 0f) {
            val right = width - (if (state.composition.candidates.isEmpty()) 56 else 42) * dp
            keys += Key("${state.settings.chineseMode.shortLabel} ▾", RectF(right - menuWidth, preeditHeight, right, headerHeight),
                control = "mode_icon", plain = true)
        }
        val candidates = state.composition.candidates
        val indices: Iterable<Int> = if (expanded && strokeFilter != null && strokeFilter.active) {
            filteredIndices(candidates, strokeFilter, state.composition.syllableCount)
        } else candidates.indices
        if (candidates.isNotEmpty()) {
            val edge = (width - 42 * dp - menuWidth).coerceAtLeast(0f)
            val strip = RectF(0f, 0f, edge, headerHeight)
            val widths = indices.map { index ->
                val cand = candidates[index]
                candidateWidth(cand.text).coerceIn(46 * dp, maxOf(46 * dp, edge))
            }
            stripLimit = (widths.sum() - edge).coerceAtLeast(0f)
            var left = -stripOffset.coerceIn(0f, stripLimit)
            indices.forEachIndexed { displayIndex, index ->
                val candidate = candidates[index]
                val right = left + widths[displayIndex]
                if (right > 0 && left < edge) {
                    keys += Key(
                        candidate.text,
                        RectF(left, 0f, right, headerHeight),
                        KeyboardAction.Select(index, candidate, state.inputVersion.takeIf { it != 0L }),
                        gesture = Gesture.StripScroll,
                        accent = displayIndex == 0 || candidate.pinned,
                        plain = true,
                        typoHighlight = candidate.corrected,
                        clip = strip,
                    )
                }
                left = right
            }
            keys += Key(
                if (expanded) "∧" else "∨",
                RectF(edge + menuWidth, 0f, width, headerHeight),
                control = "expand",
                plain = true,
            )
        } else if (state.composition.active) {
            // Keep header divider & clear button even if 0 candidates match an unusual prefix
            keys += Key(
                "清空",
                RectF(width - 56 * dp, 0f, width - 6 * dp, headerHeight),
                KeyboardAction.Clear,
                plain = true,
                mutedText = true,
            )
        }
        if (expanded && candidates.isNotEmpty()) {
            val gridTop = if (strokeFilter != null) {
                buildStrokeControls(gridLeft, width, strokeFilter, state.composition.syllableCount)
            } else headerHeight
            val viewport = RectF(gridLeft, gridTop, width, height)
            val availableWidth = viewport.width().coerceAtLeast(1f)
            val minHeight = 42 * dp
            val columns = (availableWidth / (76 * dp)).toInt().coerceAtLeast(1)
            val cellWidth = availableWidth / columns
            val grid = mutableListOf<Key>()
            var rowStart = 0
            var occupiedColumns = 0
            var rowHeight = minHeight
            var rowTop = gridTop

            fun finishRow() {
                for (index in rowStart until grid.size) grid[index].bounds.bottom = rowTop + rowHeight
                rowTop += rowHeight
                rowStart = grid.size
                occupiedColumns = 0
                rowHeight = minHeight
            }

            indices.forEachIndexed { displayIndex, index ->
                val candidate = candidates[index]
                val label = candidate.text
                val bold = displayIndex == 0 || candidate.pinned
                val desiredWidth = expandedCandidateWidth(label, bold)
                val span = if ('\n' in label) columns else
                    kotlin.math.ceil(desiredWidth / cellWidth).toInt().coerceIn(1, columns)
                if (occupiedColumns + span > columns) finishRow()
                val left = gridLeft + occupiedColumns * cellWidth
                val right = (left + span * cellWidth).coerceAtMost(width)
                if (span == columns) {
                    rowHeight = maxOf(rowHeight, expandedCandidateHeight(label, bold, right - left))
                }
                grid += Key(
                    candidate.text,
                    RectF(left, rowTop, right, rowTop + rowHeight),
                    KeyboardAction.Select(index, candidate, state.inputVersion.takeIf { it != 0L }),
                    gesture = Gesture.GridScroll,
                    accent = displayIndex == 0 || candidate.pinned,
                    plain = true,
                    typoHighlight = candidate.corrected,
                    clip = viewport,
                )
                occupiedColumns += span
            }
            finishRow()
            gridLimit = (rowTop - height).coerceAtLeast(0f)
            val offset = gridOffset.coerceIn(0f, gridLimit)
            for (key in grid) {
                key.bounds.offset(0f, -offset)
                if (key.bounds.bottom > viewport.top && key.bounds.top < viewport.bottom) keys += key
            }
            if (indices.none()) {
                keys += Key(
                    "无匹配 · 清除筛选",
                    RectF(gridLeft, gridTop, width, minOf(height, gridTop + 48 * dp)),
                    control = "stroke_clear_empty",
                    plain = true,
                )
            }
            keys += Key("", viewport, gesture = Gesture.GridScroll, control = "candidate_grid_background")
            return true
        }
        return false
    }

    private fun filteredIndices(candidates: List<Candidate>, filter: StrokeFilter, syllables: Int): List<Int> {
        val query = filter to syllables
        if (strokeCandidates === candidates && strokeQuery == query) return strokeIndices
        val matched = mutableListOf<Int>()
        val unknown = mutableListOf<Int>()
        val segmented = mutableListOf<Int>()
        val masks = filter.strokes.map { 1 shl (it - 1) }
        candidates.forEachIndexed { index, candidate ->
            if (candidate.kind == CandidateKind.Extension) return@forEachIndexed
            // Partial candidates remain available for segmented input.
            if (candidate.kind == CandidateKind.Prefix || candidate.consumedSyllables < syllables) {
                segmented += index
                return@forEachIndexed
            }
            // A full-span candidate can still have a reading that does not map one-to-one to its text.
            if (candidate.consumedSyllables != syllables || candidate.text.codePointCount(0, candidate.text.length) != syllables) {
                unknown += index
                return@forEachIndexed
            }
            var allKnown = true
            for ((slot, mask) in masks.withIndex()) {
                val strokes = candidateStrokes(candidate.text, slot)
                if (strokes == 0) allKnown = false
                else if (strokes and mask == 0) return@forEachIndexed
            }
            if (allKnown) matched += index else unknown += index
        }
        strokeCandidates = candidates
        strokeQuery = query
        strokeIndices = matched + unknown + segmented
        return strokeIndices
    }

    private fun buildStrokeControls(left: Float, right: Float, filter: StrokeFilter, syllables: Int): Float {
        val rowHeight = 48 * dp
        val labels = listOf("㇐", "丨", "丿", "丶", "𠃍")
        fun add(label: String, start: Float, end: Float, row: Int, control: String, selected: Boolean = false) {
            val top = headerHeight + row * rowHeight
            keys += Key(label, RectF(start, top, end, top + rowHeight), control = control, plain = true, accent = selected)
        }
        val count = filter.strokes.size
        val summary = (if (count > 3) "…" else "") + filter.strokes.takeLast(3).joinToString("") { labels[it - 1] }
        val available = right - left
        val clearLeft = right - maxOf(rowHeight, available * 0.3f)
        if (count >= syllables) {
            add("$summary · 撤销", left, clearLeft, 0, "stroke_undo", selected = true)
            add("清除", clearLeft, right, 0, "stroke_clear")
            return headerHeight + rowHeight
        }
        val slotLabel = "第${count + 1}字"
        val status = if (filter.active) "${slotLabel} $summary ↶" else "首笔 · $slotLabel"
        val statusControl = if (filter.active) "stroke_undo" else "stroke_status"
        if (available >= rowHeight * labels.size) {
            add(status, left, if (filter.active) clearLeft else right, 0, statusControl, selected = filter.active)
            if (filter.active) add("清除", clearLeft, right, 0, "stroke_clear")
            val step = available / labels.size
            labels.forEachIndexed { i, label ->
                add(label, left + i * step, left + (i + 1) * step, 1, "stroke:${i + 1}")
            }
        } else {
            // Keep the five touch targets across two rows on narrow one-handed layouts.
            val step = available / 3
            val compactStatus = if (filter.active) "$slotLabel ↶" else slotLabel
            add(compactStatus, left, left + step, 0, statusControl, selected = filter.active)
            labels.forEachIndexed { i, label ->
                val column = (i + 1) % 3
                add(label, left + column * step, left + (column + 1) * step, (i + 1) / 3, "stroke:${i + 1}")
            }
        }
        return headerHeight + rowHeight * 2
    }

    private data class SideItem(
        val label: String,
        val action: KeyboardAction?,
        val muted: Boolean = false,
        val locked: Boolean = false,
    )

    private fun padSideToFour(items: List<SideItem>): List<SideItem> {
        if (items.size >= 4) return items
        val result = items.toMutableList()
        for (punct in fallbackFourPunct) {
            if (result.size >= 4) break
            if (result.none { it.label == punct }) {
                result += SideItem(punct, KeyboardAction.Text(punct), muted = items.isNotEmpty())
            }
        }
        while (result.size < 4) {
            result += SideItem("·", KeyboardAction.Text("·"), muted = true)
        }
        return result
    }

    private fun chinese(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        sideOffset: Float,
        stripOffset: Float,
        gridOffset: Float,
        strokeFilter: StrokeFilter,
        candidateWidth: (String) -> Float,
    ) {
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        // Balanced golden ratio: Left 15.8%, Center 3×22.6% = 67.8%, Right (Backspace/Clear/Return) 16.4%
        val x = floatArrayOf(0f, .158f, .384f, .610f, .836f, 1f).map { it * width }
        val composition = state.composition
        val isT9Quanpin = state.settings.chineseMode == ChineseInputMode.T9Quanpin

        // Render left pinyin/punctuation column BEFORE checking `expanded`, so even when the user taps
        // `∨` to expand the candidate grid, the left pinyin column stays visible and scrollable!
        val rawSide: List<SideItem> = when {
            composition.digits.isEmpty() -> punctuation.map { SideItem(it, KeyboardAction.Text(it)) }
            composition.pinyinChoices.isNotEmpty() -> {
                composition.pinyinChoices.map { choice ->
                    val isLocked = composition.locks[choice.slot] == choice.spelling
                    SideItem(choice.spelling, KeyboardAction.Lock(choice), muted = false, locked = isLocked)
                }
            }
            isT9Quanpin -> {
                val digit = composition.digits.last()
                listOf(SideItem(digit.toString(), null, muted = true))
            }
            else -> {
                val digit = composition.digits.last()
                listOf(SideItem(digit.toString(), null, muted = true)) +
                    initials(digit, state).map { SideItem(it, null, muted = true) }
            }
        }
        val sideHeight = if (expanded && composition.candidates.isNotEmpty()) row * 4 else row * 3
        sideKeys(padSideToFour(rawSide), x[1], top, sideHeight, sideOffset, 4)

        val visibleStrokeFilter = strokeFilter.takeIf { composition.supportsStrokeFilter(state.settings.chineseMode) }
        if (buildChineseHeader(width, height, state, expanded, stripOffset, gridOffset,
                gridLeft = x[1], strokeFilter = visibleStrokeFilter, candidateWidth = candidateWidth)) return

        fun cell(column: Int, line: Int, lines: Int = 1) =
            RectF(x[column], top + line * row, x[column + 1], top + (line + lines) * row)

        for (index in 0..8) {
            val digit = index + 1
            val directDigitAction = KeyboardAction.Text(digit.toString())
            if (isT9Quanpin) {
                val label = if (state.settings.showKeyHints) t9Labels[index] else "$digit"
                val hint = if (state.settings.showKeyHints) t9QuanpinHints[index] else ""
                keys += Key(
                    label,
                    cell(1 + index % 3, index / 3),
                    KeyboardAction.Digit(digit),
                    secondaryAction = directDigitAction,
                    hint = hint,
                )
            } else {
                val custom = state.schemeHints?.digits?.getOrNull(digit)
                val initials = custom?.initials.orEmpty().split(' ').filter { it.isNotEmpty() }
                val label = if (state.settings.showKeyHints) t9Labels[index] else "$digit"
                val rawFinals = custom?.finals?.split(' ')?.filter { it.isNotEmpty() }
                val hint = if (rawFinals != null) {
                    val zeroPrefix = if ("零" in initials) listOf("零") else emptyList()
                    (zeroPrefix + rawFinals.filterNot { it in hiddenFinals }).distinct().joinToString(" ")
                } else {
                    shuangpinHints[index]
                }
                val corner = if (custom == null) {
                    cornerHints[digit].orEmpty()
                } else {
                    val standard = t9StandardLetters[digit]
                    initials.filter { it in cornerInitials || (it != "零" && it.length == 1 && it[0] !in standard) }
                        .joinToString(" ")
                }
                keys += Key(
                    label,
                    cell(1 + index % 3, index / 3),
                    KeyboardAction.Digit(digit),
                    secondaryAction = directDigitAction,
                    hint = hint.takeIf { state.settings.showKeyHints }.orEmpty(),
                    cornerHint = corner.takeIf { state.settings.showKeyHints }.orEmpty(),
                )
            }
        }
        keys += Key("⌫", cell(4, 0), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += Key("清空", cell(4, 1), KeyboardAction.Clear, control = "clear_key")
        buildUnifiedBottomRow(
            width = width,
            rowTop = top + 3 * row,
            bottom = height,
            enterTop = top + 2 * row,
            state = state,
            spaceLabel = "空格",
            spaceSecondary = KeyboardAction.Text("0"),
            switchTargetPanel = Panels.English,
            composingConfirm = true,
            commaHint = "",
            periodHint = "",
            commaSecondary = KeyboardAction.Text("，"),
            periodSecondary = KeyboardAction.Text("。"),
        )
    }

    private fun fullPinyin(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        shift: Shift,
        sideOffset: Float,
        stripOffset: Float,
        gridOffset: Float,
        strokeFilter: StrokeFilter,
        candidateWidth: (String) -> Float,
    ) {
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val mode = state.settings.chineseMode
        val composition = state.composition
        val readings = mode.isFourteen && composition.pinyinChoices.isNotEmpty() && composition.candidates.isNotEmpty()
        if (readings && !strokeFilter.active) {
            keys += Key(if (expanded) "收起 ▴" else "选音 ▾", RectF(0f, 0f, 46 * dp, preeditHeight), control = "readings")
        }
        // Only the expanded candidate grid shares space with the reading list.
        val side = if (readings && expanded) maxOf(48 * dp, width * .15f) else 0f
        if (side > 0f) {
            val items = composition.pinyinChoices.map { choice ->
                SideItem(choice.spelling, KeyboardAction.Lock(choice), locked = composition.locks[choice.slot] == choice.spelling)
            }
            sideKeys(items, side, top, row * 4, sideOffset, minOf(4, items.size))
        }
        if (buildChineseHeader(width, height, state, expanded, stripOffset, gridOffset, gridLeft = side,
                strokeFilter = strokeFilter.takeIf { composition.supportsStrokeFilter(mode) }, candidateWidth = candidateWidth)) return
        val double = mode.isLetterShuangpin
        if (double && hintMode != mode) {
            qwertyHints = JSONObject(MigalaNative.qwertyHints(mode))
            hintMode = mode
        }
        val raw = state.composition.preedit.replace("'", "")
        val pending = double && raw.length % 2 == 1
        val show = double && state.settings.shuangpinHints
        val idle = if (show) qwertyHints.optJSONObject("") else null
        val legal = if (show && pending) qwertyHints.optJSONObject(raw.takeLast(1)) else null
        val onsets = setOf("零", "zh", "ch", "sh")
        fun mnemonic(token: Char, key: Key): Key {
            if (idle == null) return key
            val parts = idle.optString(token.toString()).split('/', '·', '\n').filter { it.isNotEmpty() }.distinct()
            val valid = legal?.optString(token.toString()).orEmpty().split('/').filter { it.isNotEmpty() }
            val finals = parts.filterNot { it in onsets }.toMutableList()
            // Zero-initial codes can add a final absent from this key's normal mapping.
            val active = valid.map { if (it == "ue" && "üe" in finals) "üe" else it }.toSet()
            finals.addAll(active - finals.toSet())
            if (mode.isFourteen) finals.removeAll { it.length == 1 && it[0] in "aeiouü" }
            return key.copy(hint = finals.joinToString(" "), activeFinals = active.intersect(finals.toSet()),
                cornerHint = parts.filter { it in onsets }.joinToString(" "))
        }
        fun utilityKey(bounds: RectF): Key {
            fun action(kind: UtilityKind) = KeyboardAction.Utility(kind, state.inputVersion, mode)
            return when (val kind = composition.utility(mode)) {
                UtilityKind.Clear -> Key("清空", bounds, action(kind))
                UtilityKind.Split -> Key("分词", bounds, action(kind))
                else -> Key("，", bounds, action(kind), secondaryAction = action(UtilityKind.Period),
                    cornerHint = if (state.settings.showKeyHints) "。" else "")
            }
        }
        if (mode.isFourteen) {
            fun cell(line: Int, column: Int): RectF {
                val unit = width / if (line == 2) 6f else 5f
                return RectF(column * unit, top + line * row, (column + 1) * unit, top + (line + 1) * row)
            }
            mode.groups.forEachIndexed { index, group ->
                val token = group.first()
                keys += mnemonic(token, Key(group, cell(index / 5, index % 5 + if (index >= 10) 1 else 0),
                    KeyboardAction.Pinyin(token), control = "group_letter"))
            }
            keys += utilityKey(cell(2, 0))
            keys += Key("⌫", cell(2, 5), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        } else {
            val unit = width / 10f
            val middle = if (double && qwertyHints.optJSONObject("")?.has(";") == true) "asdfghjkl;" else "asdfghjkl"
            listOf("qwertyuiop", middle, "zxcvbnm").forEachIndexed { line, letters ->
                val start = (width - letters.length * unit) / 2f
                letters.forEachIndexed { index, letter ->
                    val ch = if (double || shift == Shift.Lower) letter else letter.uppercaseChar()
                    val sec = qwertyRowSecondary.getOrNull(line)?.getOrNull(index)
                    keys += mnemonic(letter, Key(
                        ch.toString(),
                        RectF(start + index * unit, top + line * row, start + (index + 1) * unit, top + (line + 1) * row),
                        KeyboardAction.Pinyin(ch),
                        secondaryAction = sec?.let { KeyboardAction.Text(it) },
                        cornerHint = if (!show && state.settings.showKeyHints && line == 0) sec.orEmpty() else "",
                        control = if (show) "sp_letter" else "",
                    ))
                }
            }
            // Seamless Chinese+English mixed input: when idle or shifted, expose iOS Shift (`⇧`) so user can type
            // capitalized English (`iPhone`, `WiFi`, `OK`) directly; when composing lowercase Chinese, expose `分词` (`'`).
            if (double) {
                keys += utilityKey(RectF(0f, top + 2 * row, unit * 1.5f, top + 3 * row))
            } else if (!state.composition.active || shift != Shift.Lower) {
                keys += Key(
                    if (shift == Shift.Caps) "⇪" else "⇧",
                    RectF(0f, top + 2 * row, unit * 1.5f, top + 3 * row),
                    control = "shift",
                    accent = shift != Shift.Lower,
                )
            } else {
                keys += Key("分词", RectF(0f, top + 2 * row, unit * 1.5f, top + 3 * row), KeyboardAction.Pinyin('\''))
            }
            keys += Key("⌫", RectF(width - unit * 1.5f, top + 2 * row, width, top + 3 * row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        }
        val showHints = state.settings.showKeyHints
        buildUnifiedBottomRow(
            width = width,
            rowTop = top + 3 * row,
            bottom = height,
            enterTop = top + 3 * row,
            state = state,
            spaceLabel = "空格",
            spaceSecondary = null,
            switchTargetPanel = Panels.English,
            composingConfirm = true,
            commaHint = if (showHints) "，" else "",
            periodHint = if (showHints) "。" else "",
            commaSecondary = KeyboardAction.Text("，"),
            periodSecondary = KeyboardAction.Text("。"),
        )
    }

    private fun english(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        shift: Shift,
        stripOffset: Float,
        gridOffset: Float,
        candidateWidth: (String) -> Float,
    ) {
        if (buildChineseHeader(width, height, state, expanded, stripOffset, gridOffset, gridLeft = 0f, candidateWidth = candidateWidth)) return
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val unit = width / 10f
        listOf("qwertyuiop", "asdfghjkl", "zxcvbnm").forEachIndexed { line, letters ->
            val start = (width - letters.length * unit) / 2f
            letters.forEachIndexed { index, letter ->
                val label = if (shift == Shift.Lower) letter.toString() else letter.uppercase()
                val sec = enRowSecondary.getOrNull(line)?.getOrNull(index)
                keys += Key(
                    label,
                    RectF(start + index * unit, top + line * row, start + (index + 1) * unit, top + (line + 1) * row),
                    KeyboardAction.Text(label),
                    secondaryAction = sec?.let { KeyboardAction.Text(it) },
                    cornerHint = if (state.settings.showKeyHints && line == 0) sec.orEmpty() else "",
                )
            }
        }
        keys += Key(
            if (shift == Shift.Caps) "⇪" else "⇧",
            RectF(0f, top + 2 * row, unit * 1.5f, top + 3 * row),
            control = "shift",
            accent = shift != Shift.Lower,
        )
        keys += Key("⌫", RectF(width - unit * 1.5f, top + 2 * row, width, top + 3 * row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        val showHints = state.settings.showKeyHints
        buildUnifiedBottomRow(
            width = width,
            rowTop = top + 3 * row,
            bottom = height,
            enterTop = top + 3 * row,
            state = state,
            spaceLabel = "␣",
            spaceSecondary = null,
            switchTargetPanel = if (state.allowChinese) Panels.Chinese else null,
            composingConfirm = false,
            commaHint = if (showHints) "," else "",
            periodHint = if (showHints) "." else "",
            commaSecondary = KeyboardAction.Text(","),
            periodSecondary = KeyboardAction.Text("."),
        )
    }

    /**
     * Unified bottom-row hit zones (`[123] [符] [空格] [中/英] [↵]`) shared identically across
     * `Panels.Chinese` (T9), `Panels.FullPinyin` (26-key CN), and `Panels.English` (26-key EN)
     * so thumb muscle memory and repeated `[中/英]` / `[123]` / `[符]` taps never shift position.
     */
    private fun buildUnifiedBottomRow(
        width: Float,
        rowTop: Float,
        bottom: Float,
        enterTop: Float,
        state: KeyboardUiState,
        spaceLabel: String,
        spaceSecondary: KeyboardAction?,
        switchTargetPanel: String?,
        composingConfirm: Boolean,
        commaHint: String,
        periodHint: String,
        commaSecondary: KeyboardAction?,
        periodSecondary: KeyboardAction?,
    ) {
        val numRight = width * BOTTOM_NUM_RIGHT
        val symRight = width * BOTTOM_SYM_RIGHT
        val spaceRight = width * BOTTOM_SPACE_RIGHT
        val langRight = width * BOTTOM_LANG_RIGHT

        keys += Key(
            "123",
            RectF(0f, rowTop, numRight, bottom),
            KeyboardAction.Switch(Panels.Number),
        )
        keys += Key(
            "符",
            RectF(numRight, rowTop, symRight, bottom),
            KeyboardAction.Switch(Panels.Symbols),
            secondaryAction = commaSecondary,
            cornerHint = commaHint,
        )
        keys += Key(
            spaceLabel,
            RectF(symRight, rowTop, spaceRight, bottom),
            KeyboardAction.Text(" "),
            secondaryAction = spaceSecondary,
            gesture = Gesture.Cursor,
        )
        if (switchTargetPanel != null) {
            keys += Key(
                "中 / 英",
                RectF(spaceRight, rowTop, langRight, bottom),
                KeyboardAction.Switch(switchTargetPanel),
                secondaryAction = periodSecondary,
                cornerHint = periodHint,
            )
        } else {
            keys += Key(
                ".",
                RectF(spaceRight, rowTop, langRight, bottom),
                KeyboardAction.Text("."),
                secondaryAction = KeyboardAction.Text(","),
                cornerHint = if (state.settings.showKeyHints) "," else "",
            )
        }
        keys += enterKey(state, RectF(langRight, enterTop, width, bottom), composingConfirm = composingConfirm)
    }

    private fun number(width: Float, height: Float, state: KeyboardUiState, sideOffset: Float) {
        buildToolbar(width, state)
        val top = headerHeight
        val bodyHeight = (height - top).coerceAtLeast(0f)
        val row = bodyHeight / 4f
        val x = floatArrayOf(0f, BOTTOM_NUM_RIGHT, .384f, .610f, BOTTOM_LANG_RIGHT, 1f).map { it * width }
        sideKeys(math.map { SideItem(it, KeyboardAction.Text(if (it == "−") "-" else it)) }, x[1], top, row * 3, sideOffset, 4)
        "123456789".forEachIndexed { i, char ->
            val col = 1 + i % 3
            val y = top + i / 3 * row
            keys += Key(char.toString(), RectF(x[col], y, x[col + 1], y + row), KeyboardAction.Text(char.toString()))
        }
        val right = x[4]
        keys += Key("⌫", RectF(right, top, width, top + row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += Key("@", RectF(right, top + row, width, top + 2 * row), KeyboardAction.Text("@"))

        val rowTop = top + 3 * row
        val numRight = width * BOTTOM_NUM_RIGHT
        val symRight = width * BOTTOM_SYM_RIGHT
        val zeroRight = width * 0.500f
        val spaceRight = width * BOTTOM_SPACE_RIGHT
        keys += Key("返回", RectF(0f, rowTop, numRight, height), KeyboardAction.Return)
        keys += Key("符", RectF(numRight, rowTop, symRight, height), KeyboardAction.Switch(Panels.Symbols))
        keys += Key("0", RectF(symRight, rowTop, zeroRight, height), KeyboardAction.Text("0"))
        keys += Key("␣", RectF(zeroRight, rowTop, spaceRight, height), KeyboardAction.Text(" "), gesture = Gesture.Cursor)
        keys += Key(
            ".",
            RectF(spaceRight, rowTop, right, height),
            KeyboardAction.Text("."),
            secondaryAction = KeyboardAction.Text(","),
            cornerHint = if (state.settings.showKeyHints) "," else "",
        )
        keys += enterKey(state, RectF(right, top + 2 * row, width, height))
    }

    private fun symbols(width: Float, height: Float, state: KeyboardUiState, tab: Int) {
        val tabHeight = minOf(headerHeight, height / 5)
        weightedRow(
            symbolTabs.mapIndexed { i, name -> Key(name, RectF(), control = "tab$i", accent = i == tab) to 1f },
            width,
            0f,
            tabHeight,
        )
        val cellWidth = width / 7
        val gridRows = 4
        val cellHeight = (height - tabHeight) / (gridRows + 1)
        symbols[tab].forEachIndexed { i, label ->
            val x = i % 7 * cellWidth
            val y = tabHeight + i / 7 * cellHeight
            keys += Key(label, RectF(x, y, x + cellWidth, y + cellHeight), KeyboardAction.Text(label, cursorInsidePair = tab == 2))
        }
        val rowTop = height - cellHeight
        val numRight = width * BOTTOM_NUM_RIGHT
        val symRight = width * BOTTOM_SYM_RIGHT
        val spaceRight = width * BOTTOM_SPACE_RIGHT
        val langRight = width * BOTTOM_LANG_RIGHT
        keys += Key("123", RectF(0f, rowTop, numRight, height), KeyboardAction.Switch(Panels.Number))
        keys += Key("返回", RectF(numRight, rowTop, symRight, height), KeyboardAction.Return)
        keys += Key("␣", RectF(symRight, rowTop, spaceRight, height), KeyboardAction.Text(" "), gesture = Gesture.Cursor)
        keys += Key("⌫", RectF(spaceRight, rowTop, langRight, height), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += enterKey(state, RectF(langRight, rowTop, width, height))
    }

    private companion object {
        const val BOTTOM_NUM_RIGHT = 0.158f
        const val BOTTOM_SYM_RIGHT = 0.285f
        const val BOTTOM_SPACE_RIGHT = 0.680f
        const val BOTTOM_LANG_RIGHT = 0.836f
    }

    private fun editPad(width: Float, height: Float) {
        // Clean header with title & Return button
        keys += Key("光标与文本编辑", RectF(12 * dp, 0f, width - 68 * dp, headerHeight), null, plain = true, mutedText = true)
        keys += Key("返回", RectF(width - 64 * dp, 6 * dp, width - 8 * dp, headerHeight - 6 * dp), KeyboardAction.Return, plain = true, accent = true)

        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val col = width / 4f
        fun rect(c: Int, r: Int, cw: Int = 1, rh: Int = 1) =
            RectF(c * col, top + r * row, (c + cw) * col, top + (r + rh) * row)

        // Left 3 columns: D-pad + Home/End
        keys += Key("行首", rect(0, 0), KeyboardAction.EditCommand(EditKind.LineStart))
        keys += Key("↑", rect(1, 0), KeyboardAction.EditCommand(EditKind.Up))
        keys += Key("行尾", rect(2, 0), KeyboardAction.EditCommand(EditKind.LineEnd))

        keys += Key("←", rect(0, 1), KeyboardAction.EditCommand(EditKind.Left))
        keys += Key("全选", rect(1, 1), KeyboardAction.EditCommand(EditKind.SelectAll), accent = true)
        keys += Key("→", rect(2, 1), KeyboardAction.EditCommand(EditKind.Right))

        keys += Key("复制", rect(0, 2), KeyboardAction.EditCommand(EditKind.Copy))
        keys += Key("↓", rect(1, 2), KeyboardAction.EditCommand(EditKind.Down))
        keys += Key("粘贴", rect(2, 2), KeyboardAction.EditCommand(EditKind.Paste))

        keys += Key("剪切", rect(0, 3), KeyboardAction.EditCommand(EditKind.Cut))
        keys += Key("␣", rect(1, 3, 2, 1), KeyboardAction.Text(" "), gesture = Gesture.Cursor)

        // Right column: Backspace & Return
        keys += Key("⌫", rect(3, 0, 1, 2), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += Key("完成", rect(3, 2, 1, 2), KeyboardAction.Return, accent = true)
    }

    private fun quickPhrases(width: Float, height: Float, state: KeyboardUiState, gridOffset: Float) {
        keys += Key("常用短语（点击直接上屏）", RectF(12 * dp, 0f, width - 120 * dp, headerHeight), null, plain = true, mutedText = true)
        keys += Key("管理", RectF(width - 118 * dp, 6 * dp, width - 66 * dp, headerHeight - 6 * dp), KeyboardAction.OpenSettings, plain = true, accent = true)
        keys += Key("返回", RectF(width - 62 * dp, 6 * dp, width - 8 * dp, headerHeight - 6 * dp), KeyboardAction.Return, plain = true, accent = true)

        val phrases = state.settings.quickPhrases
        val viewport = RectF(0f, headerHeight, width, height)
        val cellHeight = 44 * dp
        gridLimit = (phrases.size * cellHeight - viewport.height()).coerceAtLeast(0f)
        phrases.forEachIndexed { index, phrase ->
            val y = headerHeight + index * cellHeight - gridOffset.coerceIn(0f, gridLimit)
            if (y + cellHeight > headerHeight && y < height) {
                keys += Key(
                    phrase,
                    RectF(8 * dp, y + 2 * dp, width - 8 * dp, y + cellHeight - 2 * dp),
                    KeyboardAction.Text(phrase),
                    gesture = Gesture.GridScroll,
                    control = "phrase_item",
                    clip = viewport,
                )
            }
        }
    }

    private fun weightedRow(row: List<Pair<Key, Float>>, width: Float, top: Float, bottom: Float) {
        var x = 0f
        val unit = width / row.sumOf { it.second.toDouble() }.toFloat()
        for ((key, weight) in row) {
            val right = x + weight * unit
            keys += key.copy(bounds = RectF(x, top, right, bottom))
            x = right
        }
    }

    private fun sideKeys(
        items: List<SideItem>,
        width: Float,
        top: Float,
        height: Float,
        offset: Float,
        visibleRows: Int,
    ) {
        val viewport = RectF(0f, top, width, top + height)
        val row = maxOf(26 * dp, height / visibleRows.coerceAtLeast(1))
        sideLimit = (items.size * row - height).coerceAtLeast(0f)
        items.forEachIndexed { i, item ->
            val y = top + i * row - offset.coerceIn(0f, sideLimit)
            if (y < viewport.bottom - 0.5f * dp && y + row > viewport.top + 0.5f * dp) {
                keys += Key(
                    item.label,
                    RectF(0f, y, width, y + row),
                    item.action,
                    gesture = Gesture.SideScroll,
                    accent = item.locked,
                    mutedText = item.muted,
                    clip = viewport,
                )
            }
        }
    }
}
