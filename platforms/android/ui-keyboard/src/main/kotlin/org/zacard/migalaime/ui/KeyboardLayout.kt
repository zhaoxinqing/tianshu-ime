package org.zacard.migalaime.ui

import android.graphics.RectF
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
    val gesture: Gesture = Gesture.Tap,
    val control: String = "",
    val accent: Boolean = false,
    val plain: Boolean = false,
    val clip: RectF? = null,
)

internal class KeyboardLayout(private val dp: Float) {
    private val keys = mutableListOf<Key>()
    val preeditHeight = 28 * dp
    val stripHeight = 42 * dp
    var sideLimit = 0f
        private set
    var stripLimit = 0f
        private set
    var gridLimit = 0f
        private set
    private val labels = listOf("1", "2 abc", "3 def", "4 ghi", "5 jkl", "6 mno", "7 pqrs", "8 tuv", "9 wxyz")
    private val hints = listOf("ong ou ing", "零 a iang ai", "ch e üe er en", "r i ia uang ie", "ang an", "o in uo iong ui", "pqs ao uan", "zh sh un iu eng", "ian ua uai iao")
    private val punctuation = "， 。 ？ ！ 、 ： ； … ～ “ ” @".split(' ')
    private val math = "+ − * / = % ¥ $ : #".split(' ')
    internal val symbolTabs = listOf("中文常用", "英文半角", "成对括号", "数字序号")
    private val symbols = listOf(
        punctuation + "（ ） 《 》 「 」 · — 【 】 〈 〉 ￥".split(' '),
        ", . ? ! : ; ' \" / \\ - _ + = @ # $ % & * ~ ` ^ | < >".split(' '),
        "“” ‘’ （） 《》 「」 『』 【】 〈〉 () [] {} <>".split(' '),
        "① ② ③ ④ ⑤ ⑥ ⑦ ⑧ ⑨ ⑩ Ⅰ Ⅱ Ⅲ Ⅳ Ⅴ Ⅵ Ⅶ Ⅷ Ⅸ Ⅹ ¹ ² ³ ⁴".split(' '),
    )

    fun build(
        panel: String, width: Float, height: Float, state: KeyboardUiState,
        expanded: Boolean, shift: Shift, symbolTab: Int,
        sideOffset: Float, stripOffset: Float, gridOffset: Float, candidateWidth: (String) -> Float,
    ): List<Key> {
        keys.clear()
        sideLimit = 0f
        stripLimit = 0f
        gridLimit = 0f
        when (panel) {
            Panels.Chinese -> chinese(width, height, state, expanded, sideOffset, stripOffset, gridOffset, candidateWidth)
            Panels.English -> english(width, height, state, shift)
            Panels.Number -> number(width, height, state, sideOffset)
            Panels.Symbols -> symbols(width, height, state, symbolTab)
        }
        return keys.toList()
    }

    private fun chinese(
        width: Float, height: Float, state: KeyboardUiState, expanded: Boolean,
        sideOffset: Float, stripOffset: Float, gridOffset: Float, candidateWidth: (String) -> Float,
    ) {
        val top = preeditHeight + stripHeight
        val row = (height - top).coerceAtLeast(0f) / 4f
        val x = floatArrayOf(0f, .15f, .39f, .63f, .87f, 1f).map { it * width }
        val composition = state.composition
        val candidates = composition.candidates
        if (candidates.isNotEmpty()) {
            val edge = (width - 42 * dp).coerceAtLeast(0f)
            val strip = RectF(0f, preeditHeight, edge, top)
            val widths = candidates.map { candidateWidth(it.text).coerceIn(44 * dp, maxOf(44 * dp, edge)) }
            stripLimit = (widths.sum() - edge).coerceAtLeast(0f)
            var left = -stripOffset.coerceIn(0f, stripLimit)
            candidates.forEachIndexed { index, candidate ->
                val right = left + widths[index]
                if (right > 0 && left < edge) {
                    keys += Key(candidate.text, RectF(left, preeditHeight, right, top), KeyboardAction.Select(index, candidate),
                        gesture = Gesture.StripScroll, accent = index == 0 || candidate.pinned, plain = true, clip = strip)
                }
                left = right
            }
            keys += Key(if (expanded) "∧" else "∨", RectF(edge, preeditHeight, width, top), control = "expand", plain = true)
        }
        if (expanded && candidates.isNotEmpty()) {
            val viewport = RectF(0f, top, width, height)
            val cellHeight = 42 * dp
            val columns = (width / (84 * dp)).toInt().coerceAtLeast(1)
            val cellWidth = width / columns
            gridLimit = ((candidates.size + columns - 1) / columns * cellHeight - viewport.height()).coerceAtLeast(0f)
            candidates.forEachIndexed { index, candidate ->
                val y = top + index / columns * cellHeight - gridOffset.coerceIn(0f, gridLimit)
                if (y + cellHeight > top && y < height) {
                    val left = index % columns * cellWidth
                    keys += Key(candidate.text, RectF(left, y, left + cellWidth, y + cellHeight), KeyboardAction.Select(index, candidate),
                        gesture = Gesture.GridScroll, accent = index == 0 || candidate.pinned, plain = true, clip = viewport)
                }
            }
            return
        }
        val side = when {
            composition.digits.size >= 2 -> composition.pinyinChoices.map { it.spelling to KeyboardAction.Lock(it) }
            composition.digits.isEmpty() -> punctuation.map { it to KeyboardAction.Text(it) }
            else -> emptyList()
        }
        sideKeys(side, x[1], top, row * 3, sideOffset)
        fun cell(column: Int, line: Int, lines: Int = 1) = RectF(x[column], top + line * row, x[column + 1], top + (line + lines) * row)
        fun hint(digit: Int, default: String) = if (state.settings.showKeyHints) {
            state.schemeHints?.digits?.get(digit)?.finals ?: default
        } else ""
        for (index in 0..8) {
            val digit = index + 1
            val custom = state.schemeHints?.digits?.get(digit)
            val label = when {
                !state.settings.showKeyHints -> "$digit"
                custom == null -> labels[index]
                custom.initials.isEmpty() -> "$digit"
                else -> "$digit ${custom.initials}"
            }
            keys += Key(label, cell(1 + index % 3, index / 3), KeyboardAction.Digit(digit), hint = hint(digit, hints[index]))
        }
        keys += Key("符", cell(0, 3), KeyboardAction.Switch(Panels.Symbols))
        keys += Key("123", cell(1, 3), KeyboardAction.Switch(Panels.Number))
        keys += Key("0 / ␣", cell(2, 3), KeyboardAction.Digit(0), hint = hint(0, "u ü ei"), gesture = Gesture.Cursor)
        keys += Key("中 / 英", cell(3, 3), KeyboardAction.Switch(Panels.English))
        keys += Key("⌫", cell(4, 0), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        if (!state.privateInput) keys += Key("🎤", cell(4, 1), KeyboardAction.Voice)
        keys += Key(state.enterLabel, cell(4, 2, 2), KeyboardAction.Enter, accent = true)
    }

    private fun english(width: Float, height: Float, state: KeyboardUiState, shift: Shift) {
        val row = height / 4f
        val unit = width / 10f
        listOf("qwertyuiop", "asdfghjkl", "zxcvbnm").forEachIndexed { line, letters ->
            val start = (width - letters.length * unit) / 2f
            letters.forEachIndexed { index, letter ->
                val label = if (shift == Shift.Lower) letter.toString() else letter.uppercase()
                keys += Key(label, RectF(start + index * unit, line * row, start + (index + 1) * unit, (line + 1) * row), KeyboardAction.Text(label))
            }
        }
        keys += Key(if (shift == Shift.Caps) "⇪" else "⇧", RectF(0f, 2 * row, unit * 1.5f, 3 * row), control = "shift", accent = shift != Shift.Lower)
        keys += Key("⌫", RectF(width - unit * 1.5f, 2 * row, width, 3 * row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        val bottom = buildList {
            add(Key("123", RectF(), KeyboardAction.Switch(Panels.Number)) to 1.15f)
            add(Key("符", RectF(), KeyboardAction.Switch(Panels.Symbols)) to .8f)
            if (state.allowChinese) add(Key("中 / 英", RectF(), KeyboardAction.Switch(Panels.Chinese)) to 1.15f)
            add(Key(",", RectF(), KeyboardAction.Text(",")) to .8f)
            add(Key("␣", RectF(), KeyboardAction.Text(" "), gesture = Gesture.Cursor) to 3.6f)
            add(Key(".", RectF(), KeyboardAction.Text(".")) to .8f)
            add(Key(state.enterLabel, RectF(), KeyboardAction.Enter, accent = true) to 1.7f)
        }
        weightedRow(bottom, width, 3 * row, height)
    }

    private fun number(width: Float, height: Float, state: KeyboardUiState, sideOffset: Float) {
        val row = height / 4f
        val side = width * .16f
        val center = width * .22f
        sideKeys(math.map { it to KeyboardAction.Text(if (it == "−") "-" else it) }, side, 0f, height, sideOffset)
        "1234567890.@".forEachIndexed { i, char ->
            val x = side + (i % 3) * center
            val y = i / 3 * row
            keys += Key(char.toString(), RectF(x, y, x + center, y + row), KeyboardAction.Text(char.toString()))
        }
        val right = side + 3 * center
        keys += Key("⌫", RectF(right, 0f, width, row), KeyboardAction.Backspace, gesture = Gesture.Backspace)
        keys += Key("␣", RectF(right, row, width, 2 * row), KeyboardAction.Text(" "), gesture = Gesture.Cursor)
        keys += Key(state.enterLabel, RectF(right, 2 * row, width, 3 * row), KeyboardAction.Enter, accent = true)
        keys += Key("返回", RectF(right, 3 * row, width, height), KeyboardAction.Return)
    }

    private fun symbols(width: Float, height: Float, state: KeyboardUiState, tab: Int) {
        val tabHeight = minOf(40 * dp, height / 5)
        weightedRow(symbolTabs.mapIndexed { i, name -> Key(name, RectF(), control = "tab$i", accent = i == tab) to 1f }, width, 0f, tabHeight)
        val cellWidth = width / 7
        val gridRows = 4
        val cellHeight = (height - tabHeight) / (gridRows + 1)
        symbols[tab].forEachIndexed { i, label ->
            val x = i % 7 * cellWidth
            val y = tabHeight + i / 7 * cellHeight
            keys += Key(label, RectF(x, y, x + cellWidth, y + cellHeight), KeyboardAction.Text(label, cursorInsidePair = tab == 2))
        }
        weightedRow(listOf(
            Key("返回", RectF(), KeyboardAction.Return) to 2f,
            Key("␣", RectF(), KeyboardAction.Text(" "), gesture = Gesture.Cursor) to 3f,
            Key("⌫", RectF(), KeyboardAction.Backspace, gesture = Gesture.Backspace) to 1f,
            Key(state.enterLabel, RectF(), KeyboardAction.Enter, accent = true) to 1f,
        ), width, height - cellHeight, height)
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

    private fun sideKeys(items: List<Pair<String, KeyboardAction>>, width: Float, top: Float, height: Float, offset: Float) {
        val viewport = RectF(0f, top, width, top + height)
        val row = maxOf(30 * dp, height / if (top == 0f) 6 else 3)
        sideLimit = (items.size * row - height).coerceAtLeast(0f)
        items.forEachIndexed { i, (label, action) ->
            val y = top + i * row - offset.coerceIn(0f, sideLimit)
            if (y < viewport.bottom && y + row > viewport.top) {
                keys += Key(label, RectF(0f, y, width, y + row), action, gesture = Gesture.SideScroll, clip = viewport)
            }
        }
    }
}
