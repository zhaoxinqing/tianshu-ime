package org.zacard.migalaime.spi

object Panels {
    const val Chinese = "t9_cn"
    const val FullPinyin = "qwerty_cn"
    fun isChinese(panel: String) = panel == Chinese || panel == FullPinyin
    const val English = "qwerty_en"
    const val Number = "num_pad"
    const val Symbols = "symbol_basic"
}

enum class ChineseInputMode(val nativeCode: Int, val displayName: String, val shortLabel: String) {
    T9Shuangpin(0, "九宫格米旮旯3双拼", "米旮旯3"),
    T9Quanpin(1, "九宫格全拼", "九宫全拼"),
    QwertyQuanpin(2, "26键全拼", "26全拼");

    val panelId: String get() = if (this == QwertyQuanpin) Panels.FullPinyin else Panels.Chinese

    fun next(): ChineseInputMode = entries[(ordinal + 1) % entries.size]

    companion object {
        fun fromCode(code: Int): ChineseInputMode = entries.firstOrNull { it.nativeCode == code } ?: T9Shuangpin
    }
}

enum class CandidateKind { WholeSentence, Word, Prefix, Character, Extension }

data class Candidate(
    val text: String,
    val pinyin: String,
    val kind: CandidateKind,
    val consumedSyllables: Int,
    val pinned: Boolean = false,
    val score: Float = 0f,
)

data class PinyinChoice(val slot: Int, val spelling: String)

data class Composition(
    val preedit: String = "",
    val digits: List<Int> = emptyList(),
    val locks: Map<Int, String> = emptyMap(),
    val candidates: List<Candidate> = emptyList(),
    val pinyinChoices: List<PinyinChoice> = emptyList(),
    val syllableCount: Int = (digits.size + 1) / 2,
) {
    val active: Boolean get() = preedit.isNotEmpty()
}

data class KeyboardSettings(
    val showKeyHints: Boolean = true,
    val haptics: Boolean = true,
    val hapticStrength: Int = 2,
    val heightPercent: Int = 100,
    val hapticDurationMillis: Int = 0,
    val chineseMode: ChineseInputMode = ChineseInputMode.T9Shuangpin,
    val neuralRerankEnabled: Boolean = true,
) {
    val fullPinyin: Boolean get() = chineseMode == ChineseInputMode.QwertyQuanpin
}

data class SchemeKeyHints(val digits: List<Row>) {
    data class Row(val initials: String, val finals: String)
}

data class KeyboardUiState(
    val composition: Composition = Composition(),
    val settings: KeyboardSettings = KeyboardSettings(),
    val enterLabel: String = "↵",
    val allowChinese: Boolean = true,
    val privateInput: Boolean = false,
    val voiceStatus: String = "",
    val voiceLevel: Int = 0,
    val voiceRecording: Boolean = false,
    val voiceError: Boolean = false,
    val schemeHints: SchemeKeyHints? = null,
    val aiModelActive: Boolean = false,
    val aiPromotedText: String? = null,
)

sealed interface KeyboardAction {
    data class Pinyin(val letter: Char) : KeyboardAction
    data object TogglePinyin : KeyboardAction
    data class SetMode(val mode: ChineseInputMode) : KeyboardAction
    data object OpenSettings : KeyboardAction
    data object DismissKeyboard : KeyboardAction
    data class Digit(val value: Int) : KeyboardAction
    data class Text(val value: String, val cursorInsidePair: Boolean = false) : KeyboardAction
    data class Select(val index: Int, val candidate: Candidate) : KeyboardAction
    data class Lock(val choice: PinyinChoice) : KeyboardAction
    data class Pin(val candidate: Candidate) : KeyboardAction
    data class Block(val candidate: Candidate) : KeyboardAction
    data class Cursor(val delta: Int) : KeyboardAction
    data class Switch(val panelId: String) : KeyboardAction
    data object Return : KeyboardAction
    data object Backspace : KeyboardAction
    data object Clear : KeyboardAction
    data object Enter : KeyboardAction
    data object Voice : KeyboardAction
    data object VoiceDown : KeyboardAction
    data object VoiceHold : KeyboardAction
    data object VoiceRelease : KeyboardAction
    data object VoiceCancel : KeyboardAction
}
