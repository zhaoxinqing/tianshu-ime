package org.zacard.migalaime.ui

import android.graphics.RectF
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.Panels

internal enum class Gesture { Tap, Backspace, Cursor, SideScroll, StripScroll, GridScroll }
internal enum class Shift { Lower, Once, Caps }

internal data class Key(
    val label: String,
    val bounds: RectF,
    val action: KeyboardAction? = null,
    val hint: String = "",
    val cornerHint: String = "",
    val gesture: Gesture = Gesture.Tap,
    val control: String = "",
    val accent: Boolean = false,
    val plain: Boolean = false,
    val mutedText: Boolean = false,
    val aiHighlight: Boolean = false,
    val clip: RectF? = null,
)

const val KEYBOARD_HEADER_DP = 52
const val KEYBOARD_BODY_DP = 216
private const val PREEDIT_DP = 18

internal class KeyboardLayout(private val dp: Float) {
    private val keys = mutableListOf<Key>()
    val headerHeight = KEYBOARD_HEADER_DP * dp
    val preeditHeight = PREEDIT_DP * dp
    var sideLimit = 0f
        private set
    var stripLimit = 0f
        private set
    var gridLimit = 0f
        private set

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
    private val math = "+ − * / = % ¥ $ : #".split(' ')
    internal val symbolTabs = listOf("中文常用", "英文半角", "成对括号", "数字序号")
    private val symbols = listOf(
        punctuation + "（ ） 《 》 「 」 · — 【 】 〈 〉 ￥".split(' '),
        ", . ? ! : ; ' \" / \\ - _ + = @ # $ % & * ~ ` ^ | < >".split(' '),
        "“” ‘’ （） 《》 「」 『』 【】 〈〉 () [] {} <>".split(' '),
        "① ② ③ ④ ⑤ ⑥ ⑦ ⑧ ⑨ ⑩ Ⅰ Ⅱ Ⅲ Ⅳ Ⅴ Ⅵ Ⅶ Ⅷ Ⅸ Ⅹ ¹ ² ³ ⁴".split(' '),
    )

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
        candidateWidth: (String) -> Float,
    ): List<Key> {
        keys.clear()
        sideLimit = 0f
        stripLimit = 0f
        gridLimit = 0f
        when (panel) {
            Panels.Chinese -> chinese(width, height, state, expanded, sideOffset, stripOffset, gridOffset, candidateWidth)
            Panels.FullPinyin -> fullPinyin(width, height, state, expanded, stripOffset, gridOffset, candidateWidth)
            Panels.English -> english(width, height, state, shift)
            Panels.Number -> number(width, height, state, sideOffset)
            Panels.Symbols -> symbols(width, height, state, symbolTab)
        }
        return keys.toList()
    }

    private fun buildToolbar(width: Float, state: KeyboardUiState) {
        if (state.voiceStatus.isNotEmpty()) {
            // Voice status pill occupies the header; add an explicit cancel button on the right.
            val cancelWidth = 42 * dp
            keys += Key(
                "✕",
                RectF(width - cancelWidth - 8 * dp, 6 * dp, width - 8 * dp, headerHeight - 6 * dp),
                KeyboardAction.VoiceCancel,
                plain = true,
            )
            return
        }
        val padX = 6 * dp
        val iconW = 42 * dp
        val top = 4 * dp
        val bottom = headerHeight - 4 * dp

        // Left: Settings icon button
        val settingsLeft = padX
        val settingsRight = settingsLeft + iconW
        keys += Key("⚙", RectF(settingsLeft, top, settingsRight, bottom), KeyboardAction.OpenSettings, plain = true)

        // Right cluster: Dismiss button + Voice button
        var rightCursor = width - padX
        val dismissLeft = rightCursor - iconW
        keys += Key("⌄", RectF(dismissLeft, top, rightCursor, bottom), KeyboardAction.DismissKeyboard, plain = true)
        rightCursor = dismissLeft - 2 * dp
        if (!state.privateInput) {
            val voiceLeft = rightCursor - iconW
            keys += Key("🎤", RectF(voiceLeft, top, rightCursor, bottom), KeyboardAction.Voice, plain = true)
            rightCursor = voiceLeft - 4 * dp
        }

        // Left-center: Mode switcher pill (or brand title in non-Chinese fields)
        val availableCenter = (rightCursor - (settingsRight + 6 * dp)).coerceAtLeast(48 * dp)
        val modeLeft = settingsRight + 6 * dp
        val modeWidth = (if (state.allowChinese) 96 * dp else 84 * dp).coerceAtMost(availableCenter)
        val modeRight = modeLeft + modeWidth
        if (state.allowChinese) {
            keys += Key(
                "${state.settings.chineseMode.shortLabel} ▾",
                RectF(modeLeft, top, modeRight, bottom),
                KeyboardAction.TogglePinyin,
                plain = true,
                accent = true,
            )
            // Compact AI active status pill right beside mode switcher when local neural LM is ready
            if (state.aiModelActive && rightCursor - (modeRight + 6 * dp) >= 52 * dp) {
                val aiLeft = modeRight + 6 * dp
                val aiRight = (aiLeft + 54 * dp).coerceAtMost(rightCursor)
                keys += Key(
                    "✦ AI",
                    RectF(aiLeft, top, aiRight, bottom),
                    KeyboardAction.OpenSettings,
                    control = "ai_badge",
                    plain = true,
                    aiHighlight = true,
                )
            }
        } else {
            keys += Key("米旮旯", RectF(modeLeft, top, modeRight, bottom), null, plain = true, mutedText = true)
        }
    }

    private fun buildChineseHeader(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        stripOffset: Float,
        gridOffset: Float,
        candidateWidth: (String) -> Float,
    ): Boolean {
        if (state.voiceStatus.isNotEmpty() || (!state.composition.active && state.composition.candidates.isEmpty())) {
            buildToolbar(width, state)
            return false
        }
        val candidates = state.composition.candidates
        val candidateTop = if (state.composition.active) preeditHeight else 0f
        if (candidates.isNotEmpty()) {
            val edge = (width - 44 * dp).coerceAtLeast(0f)
            val strip = RectF(0f, candidateTop, edge, headerHeight)
            val widths = candidates.mapIndexed { idx, cand ->
                val extra = if (idx == 0 && state.aiPromotedText == cand.text) 14 * dp else 0f
                (candidateWidth(cand.text) + extra).coerceIn(46 * dp, maxOf(46 * dp, edge))
            }
            stripLimit = (widths.sum() - edge).coerceAtLeast(0f)
            var left = -stripOffset.coerceIn(0f, stripLimit)
            candidates.forEachIndexed { index, candidate ->
                val right = left + widths[index]
                val promoted = index == 0 && state.aiPromotedText == candidate.text
                if (right > 0 && left < edge) {
                    keys += Key(
                        candidate.text,
                        RectF(left, candidateTop, right, headerHeight),
                        KeyboardAction.Select(index, candidate),
                        gesture = Gesture.StripScroll,
                        accent = index == 0 || candidate.pinned,
                        plain = true,
                        aiHighlight = promoted,
                        clip = strip,
                    )
                }
                left = right
            }
            keys += Key(
                if (expanded) "∧" else "∨",
                RectF(edge, candidateTop, width, headerHeight),
                control = "expand",
                plain = true,
            )
        }
        if (expanded && candidates.isNotEmpty()) {
            val viewport = RectF(0f, headerHeight, width, height)
            val cellHeight = 42 * dp
            val columns = (width / (84 * dp)).toInt().coerceAtLeast(1)
            val cellWidth = width / columns
            gridLimit = ((candidates.size + columns - 1) / columns * cellHeight - viewport.height()).coerceAtLeast(0f)
            candidates.forEachIndexed { index, candidate ->
                val y = headerHeight + index / columns * cellHeight - gridOffset.coerceIn(0f, gridLimit)
                val promoted = index == 0 && state.aiPromotedText == candidate.text
                if (y + cellHeight > headerHeight && y < height) {
                    val left = index % columns * cellWidth
                    keys += Key(
                        candidate.text,
                        RectF(left, y, left + cellWidth, y + cellHeight),
                        KeyboardAction.Select(index, candidate),
                        gesture = Gesture.GridScroll,
                        accent = index == 0 || candidate.pinned,
                        plain = true,
                        aiHighlight = promoted,
                        clip = viewport,
                    )
                }
            }
            return true
        }
        return false
    }

    private fun chinese(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        sideOffset: Float,
        stripOffset: Float,
        gridOffset: Float,
        candidateWidth: (String) -> Float,
    ) {
        if (buildChineseHeader(width, height, state, expanded, stripOffset, gridOffset, candidateWidth)) return
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val x = floatArrayOf(0f, .14f, .39f, .64f, .87f, 1f).map { it * width }
        val composition = state.composition
        val isT9Quanpin = state.settings.chineseMode == ChineseInputMode.T9Quanpin

        val side: List<Triple<String, KeyboardAction?, Boolean>> = when {
            composition.digits.isEmpty() -> punctuation.map { Triple(it, KeyboardAction.Text(it), false) }
            isT9Quanpin -> {
                if (composition.pinyinChoices.isNotEmpty()) {
                    composition.pinyinChoices.map { Triple(it.spelling, KeyboardAction.Lock(it), false) }
                } else {
                    val digit = composition.digits.last()
                    listOf(Triple(digit.toString(), null, true))
                }
            }
            composition.digits.size % 2 == 1 -> {
                val digit = composition.digits.last()
                listOf(Triple(digit.toString(), null, true)) + initials(digit, state).map { Triple(it, null, true) }
            }
            else -> composition.pinyinChoices.map { Triple(it.spelling, KeyboardAction.Lock(it), false) }
        }
        sideKeys(side, x[1], top, row * 4, sideOffset, 4)

        fun cell(column: Int, line: Int, lines: Int = 1) =
            RectF(x[column], top + line * row, x[column + 1], top + (line + lines) * row)

        for (index in 0..8) {
            val digit = index + 1
            if (isT9Quanpin) {
                val label = if (state.settings.showKeyHints) t9Labels[index] else "$digit"
                val hint = if (state.settings.showKeyHints) t9QuanpinHints[index] else ""
                keys += Key(label, cell(1 + index % 3, index / 3), KeyboardAction.Digit(digit), hint = hint)
            } else {
                val custom = state.schemeHints?.digits?.getOrNull(digit)
                val initials = custom?.initials.orEmpty().split(' ').filter { it.isNotEmpty() }
                // P1-2: Always preserve standard T9 primary labels (2 abc .. 9 wxyz) so a/e/i/o/u never vanish!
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
                    hint = hint.takeIf { state.settings.showKeyHints }.orEmpty(),
                    cornerHint = corner.takeIf { state.settings.showKeyHints }.orEmpty(),
                )
            }
        }
        val numeric = cell(1, 3)
        keys += Key("符", RectF(numeric.left, numeric.top, numeric.centerX(), numeric.bottom), KeyboardAction.Switch(Panels.Symbols))
        keys += Key("123", RectF(numeric.centerX(), numeric.top, numeric.right, numeric.bottom), KeyboardAction.Switch(Panels.Number))
        keys += Key("空格", cell(2, 3), KeyboardAction.Text(" "), gesture = Gesture.Cursor)
        keys += Key("中 / 英", cell(3, 3), KeyboardAction.Switch(Panels.English))
        keys += Key("⌫", cell(4, 0), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        if (!state.privateInput) keys += Key("🎤", cell(4, 1), KeyboardAction.Voice)
        keys += Key(state.enterLabel, cell(4, 2, 2), KeyboardAction.Enter, accent = true)
    }

    private fun fullPinyin(
        width: Float,
        height: Float,
        state: KeyboardUiState,
        expanded: Boolean,
        stripOffset: Float,
        gridOffset: Float,
        candidateWidth: (String) -> Float,
    ) {
        if (buildChineseHeader(width, height, state, expanded, stripOffset, gridOffset, candidateWidth)) return
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val unit = width / 10f
        listOf("qwertyuiop", "asdfghjkl", "zxcvbnm").forEachIndexed { line, letters ->
            val start = (width - letters.length * unit) / 2f
            letters.forEachIndexed { index, letter ->
                val label = letter.toString()
                keys += Key(
                    label,
                    RectF(start + index * unit, top + line * row, start + (index + 1) * unit, top + (line + 1) * row),
                    KeyboardAction.Pinyin(letter),
                )
            }
        }
        keys += Key("分词", RectF(0f, top + 2 * row, unit * 1.5f, top + 3 * row), KeyboardAction.Pinyin('\''))
        keys += Key("⌫", RectF(width - unit * 1.5f, top + 2 * row, width, top + 3 * row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        val bottom = buildList {
            add(Key("123", RectF(), KeyboardAction.Switch(Panels.Number)) to 1.15f)
            add(Key("符", RectF(), KeyboardAction.Switch(Panels.Symbols)) to .85f)
            add(Key("中 / 英", RectF(), KeyboardAction.Switch(Panels.English)) to 1.25f)
            add(Key("空格", RectF(), KeyboardAction.Text(" "), gesture = Gesture.Cursor) to 3.45f)
            add(Key("，", RectF(), KeyboardAction.Text("，")) to .8f)
            add(Key("。", RectF(), KeyboardAction.Text("。")) to .8f)
            add(Key(state.enterLabel, RectF(), KeyboardAction.Enter, accent = true) to 1.7f)
        }
        weightedRow(bottom, width, top + 3 * row, height)
    }

    private fun english(width: Float, height: Float, state: KeyboardUiState, shift: Shift) {
        buildToolbar(width, state)
        val top = headerHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val unit = width / 10f
        listOf("qwertyuiop", "asdfghjkl", "zxcvbnm").forEachIndexed { line, letters ->
            val start = (width - letters.length * unit) / 2f
            letters.forEachIndexed { index, letter ->
                val label = if (shift == Shift.Lower) letter.toString() else letter.uppercase()
                keys += Key(
                    label,
                    RectF(start + index * unit, top + line * row, start + (index + 1) * unit, top + (line + 1) * row),
                    KeyboardAction.Text(label),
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
        val bottom = buildList {
            add(Key("123", RectF(), KeyboardAction.Switch(Panels.Number)) to 1.15f)
            add(Key("符", RectF(), KeyboardAction.Switch(Panels.Symbols)) to .8f)
            if (state.allowChinese) add(Key("中 / 英", RectF(), KeyboardAction.Switch(Panels.Chinese)) to 1.15f)
            add(Key(",", RectF(), KeyboardAction.Text(",")) to .8f)
            add(Key("␣", RectF(), KeyboardAction.Text(" "), gesture = Gesture.Cursor) to 3.6f)
            add(Key(".", RectF(), KeyboardAction.Text(".")) to .8f)
            add(Key(state.enterLabel, RectF(), KeyboardAction.Enter, accent = true) to 1.7f)
        }
        weightedRow(bottom, width, top + 3 * row, height)
    }

    private fun number(width: Float, height: Float, state: KeyboardUiState, sideOffset: Float) {
        buildToolbar(width, state)
        val top = headerHeight
        val bodyHeight = (height - top).coerceAtLeast(0f)
        val row = bodyHeight / 4f
        val side = width * .16f
        val center = width * .22f
        sideKeys(math.map { Triple(it, KeyboardAction.Text(if (it == "−") "-" else it), false) }, side, top, bodyHeight, sideOffset, 5)
        "1234567890.@".forEachIndexed { i, char ->
            val x = side + (i % 3) * center
            val y = top + i / 3 * row
            keys += Key(char.toString(), RectF(x, y, x + center, y + row), KeyboardAction.Text(char.toString()))
        }
        val right = side + 3 * center
        keys += Key("⌫", RectF(right, top, width, top + row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += Key("␣", RectF(right, top + row, width, top + 2 * row), KeyboardAction.Text(" "), gesture = Gesture.Cursor)
        keys += Key(state.enterLabel, RectF(right, top + 2 * row, width, top + 3 * row), KeyboardAction.Enter, accent = true)
        keys += Key("返回", RectF(right, top + 3 * row, width, height), KeyboardAction.Return)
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
        weightedRow(
            listOf(
                Key("返回", RectF(), KeyboardAction.Return) to 2f,
                Key("␣", RectF(), KeyboardAction.Text(" "), gesture = Gesture.Cursor) to 3f,
                Key("⌫", RectF(), KeyboardAction.Backspace, gesture = Gesture.Backspace) to 1f,
                Key(state.enterLabel, RectF(), KeyboardAction.Enter, accent = true) to 1f,
            ),
            width,
            height - cellHeight,
            height,
        )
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
        items: List<Triple<String, KeyboardAction?, Boolean>>,
        width: Float,
        top: Float,
        height: Float,
        offset: Float,
        visibleRows: Int,
    ) {
        val viewport = RectF(0f, top, width, top + height)
        val row = maxOf(30 * dp, height / visibleRows.coerceAtLeast(1))
        sideLimit = (items.size * row - height).coerceAtLeast(0f)
        items.forEachIndexed { i, (label, action, muted) ->
            val y = top + i * row - offset.coerceIn(0f, sideLimit)
            if (y < viewport.bottom && y + row > viewport.top) {
                keys += Key(
                    label,
                    RectF(0f, y, width, y + row),
                    action,
                    gesture = Gesture.SideScroll,
                    mutedText = muted,
                    clip = viewport,
                )
            }
        }
    }
}
