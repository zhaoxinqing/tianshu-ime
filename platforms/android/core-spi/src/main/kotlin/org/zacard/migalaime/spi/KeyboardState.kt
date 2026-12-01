package org.zacard.migalaime.spi

object Panels {
    const val Chinese = "t9_cn"
    const val English = "qwerty_en"
    const val Number = "num_pad"
    const val Symbols = "symbol_basic"
}

enum class CandidateKind { WholeSentence, Word, Prefix, Character, Extension }

data class Candidate(
    val text: String,
    val pinyin: String,
    val kind: CandidateKind,
    val consumedSyllables: Int,
    val pinned: Boolean = false,
)

data class PinyinChoice(val slot: Int, val spelling: String)

data class Composition(
    val preedit: String = "",
    val digits: List<Int> = emptyList(),
    val locks: Map<Int, String> = emptyMap(),
    val candidates: List<Candidate> = emptyList(),
    val pinyinChoices: List<PinyinChoice> = emptyList(),
) {
    val active: Boolean get() = preedit.isNotEmpty()
}

data class KeyboardSettings(
    val showKeyHints: Boolean = true,
    val haptics: Boolean = true,
    val hapticStrength: Int = 2,
    val heightPercent: Int = 100,
    val hapticDurationMillis: Int = 0,
)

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
    val schemeHints: SchemeKeyHints? = null,
)

sealed interface KeyboardAction {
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
