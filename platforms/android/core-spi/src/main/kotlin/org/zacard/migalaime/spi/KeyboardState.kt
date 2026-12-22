package org.zacard.migalaime.spi

object Panels {
    const val Chinese = "t9_cn"
    const val FullPinyin = "qwerty_cn"
    fun isChinese(panel: String) = panel == Chinese || panel == FullPinyin
    const val English = "qwerty_en"
    const val Number = "num_pad"
    const val Symbols = "symbol_basic"
    const val Edit = "edit_pad"
    const val Phrases = "quick_phrases"
}

enum class ChineseInputMode(val nativeCode: Int, val displayName: String, val shortLabel: String) {
    T9Shuangpin(0, "九宫格天枢双拼", "天枢双拼"),
    T9Quanpin(1, "九宫格全拼", "九宫全拼"),
    QwertyQuanpin(2, "26键全拼", "26全拼"),
    Xiaohe(3, "全键双拼 · 小鹤双拼", "小鹤"),
    Ziranma(4, "全键双拼 · 自然码", "自然码"),
    Microsoft(5, "全键双拼 · 微软双拼", "微软"),
    Sogou(6, "全键双拼 · 搜狗双拼", "搜狗"),
    SmartABC(7, "全键双拼 · 智能 ABC", "ABC"),
    Jiajia(8, "全键双拼 · 拼音加加", "加加"),
    FourteenQuanpin(12, "14键全拼", "14全拼"),
    FourteenXiaohe(13, "14键双拼 · 小鹤双拼", "14小鹤"),
    FourteenZiranma(14, "14键双拼 · 自然码", "14自然"),
    FourteenMicrosoft(15, "14键双拼 · 微软双拼", "14微软"),
    FourteenSogou(16, "14键双拼 · 搜狗双拼", "14搜狗"),
    FourteenSmartABC(17, "14键双拼 · 智能 ABC", "14ABC"),
    FourteenJiajia(18, "14键双拼 · 拼音加加", "14加加");

    val isShuangpin26: Boolean get() = nativeCode in 3..8
    val isFourteen: Boolean get() = nativeCode in 12..18
    val isShuangpin14: Boolean get() = nativeCode in 13..18
    val isLetterShuangpin: Boolean get() = isShuangpin26 || isShuangpin14
    val baseProfile: ChineseInputMode get() = if (isShuangpin14) fromCode(nativeCode - 10) else this
    val panelId: String get() = if (this == QwertyQuanpin || isShuangpin26 || isFourteen) Panels.FullPinyin else Panels.Chinese
    val groups: List<String> get() = listOf("QW", "ER", "TY", "UI", "OP", "AS", "DF", "GH", "JK",
        if (this == FourteenMicrosoft || this == FourteenSogou) "L;" else "L", "ZX", "CV", "BN", "M")

    companion object {
        fun fromCode(code: Int): ChineseInputMode = entries.firstOrNull { it.nativeCode == code } ?: T9Shuangpin
    }
}

enum class ImeThemePreset(val id: String, val displayName: String) {
    IosMinimal("ios_minimal", "iOS 原生极简"),
    WeChatClean("wechat_clean", "清润浅灰"),
    PureLight("pure_light", "极简纯白"),
    MorandiViolet("morandi_violet", "莫兰迪星语");

    companion object {
        fun fromId(id: String?): ImeThemePreset = entries.firstOrNull { it.id == id } ?: IosMinimal
    }
}

enum class OneHandedMode(val code: Int, val displayName: String) {
    Off(0, "标准全宽"),
    Left(1, "左手单手"),
    Right(2, "右手单手");

    fun next(): OneHandedMode = entries[(ordinal + 1) % entries.size]

    companion object {
        fun fromCode(code: Int): OneHandedMode = entries.firstOrNull { it.code == code } ?: Off
    }
}

enum class EditKind {
    Left, Right, Up, Down, LineStart, LineEnd, SelectAll, Copy, Cut, Paste,
}

object FuzzyFlags {
    const val Z_ZH = 1 shl 0
    const val C_CH = 1 shl 1
    const val S_SH = 1 shl 2
    const val N_L = 1 shl 3
    const val F_H = 1 shl 4
    const val R_L = 1 shl 5
    const val IN_ING = 1 shl 6
    const val EN_ENG = 1 shl 7
    const val AN_ANG = 1 shl 8
    const val IAN_IANG = 1 shl 9
    const val UAN_UANG = 1 shl 10

    val options: List<Pair<Int, String>> = listOf(
        Z_ZH to "z = zh（平翘舌）",
        C_CH to "c = ch（平翘舌）",
        S_SH to "s = sh（平翘舌）",
        N_L to "n = l（鼻边音）",
        F_H to "f = h（唇齿/舌根）",
        R_L to "r = l",
        IN_ING to "in = ing（前后鼻音）",
        EN_ENG to "en = eng（前后鼻音）",
        AN_ANG to "an = ang（前后鼻音）",
        IAN_IANG to "ian = iang",
        UAN_UANG to "uan = uang",
    )
}

val DefaultQuickPhrases = listOf(
    "好的，收到，谢谢！",
    "我现在不太方便，稍后回复你。",
    "不好意思，让你久等了。",
    "我已经在路上了，马上到。",
    "麻烦发一下定位或具体地址。",
    "没问题，就按这个方案推进。",
)

enum class CandidateKind { WholeSentence, Word, Prefix, Character, Extension }

data class Candidate(
    val text: String,
    val pinyin: String,
    val kind: CandidateKind,
    val consumedSyllables: Int,
    val pinned: Boolean = false,
    val score: Float = 0f,
    val corrected: Boolean = false,
    val userBoosted: Boolean = false,
    val consumedUnits: Int? = null,
)

data class PinyinChoice(val slot: Int, val spelling: String)

data class Composition(
    val preedit: String = "",
    val digits: List<Int> = emptyList(),
    val locks: Map<Int, String> = emptyMap(),
    val candidates: List<Candidate> = emptyList(),
    val pinyinChoices: List<PinyinChoice> = emptyList(),
    val syllableCount: Int = (digits.size + 1) / 2,
    val focusSlot: Int? = null,
    val rankingSlots: List<Int>? = null,
) {
    val active: Boolean get() = preedit.isNotEmpty()

    fun canMix(mode: ChineseInputMode, top: Candidate? = candidates.firstOrNull()): Boolean {
        if (!active) return true
        if (top == null) return false
        val units = preedit.count { it != '\'' }
        if (top.consumedUnits != units) return false
        // A whole span may still be a decoder completion, e.g. niha → ni hao.
        return if (mode.isLetterShuangpin || mode == ChineseInputMode.T9Shuangpin) {
            units == top.consumedSyllables * 2
        } else units == top.pinyin.count { it.isLetter() }
    }

    fun utility(mode: ChineseInputMode): UtilityKind = when {
        !active -> UtilityKind.Comma
        mode.isFourteen -> UtilityKind.Clear
        mode.isLetterShuangpin && preedit.count { it != '\'' } % 2 == 1 -> UtilityKind.Clear
        else -> UtilityKind.Split
    }
}

enum class FinalHighlight(val label: String, private val light: String, private val night: String) {
    Theme("跟随主题", "#0062CC", "#65D8FF"),
    Blue("蓝", "#1658DA", "#92C9FF"),
    Teal("青绿", "#007567", "#64EBD3"),
    Orange("橙", "#AC4800", "#FFBF79"),
    Purple("紫", "#7936CA", "#D3B5FF"),
    Rose("玫红", "#B11B60", "#FFA9D4");

    fun color(preset: ImeThemePreset, dark: Boolean): String {
        val option = if (this != Theme) this else when (preset) {
            ImeThemePreset.WeChatClean -> Teal
            ImeThemePreset.MorandiViolet -> Purple
            ImeThemePreset.PureLight -> Blue
            else -> Theme
        }
        return if (dark) option.night else option.light
    }
}

data class KeyboardSettings(
    val showKeyHints: Boolean = true,
    val haptics: Boolean = true,
    val hapticStrength: Int = 2,
    val heightPercent: Int = 100,
    val hapticDurationMillis: Int = 0,
    val chineseMode: ChineseInputMode = ChineseInputMode.T9Shuangpin,
    val neuralRerankEnabled: Boolean = true,
    val themePreset: ImeThemePreset = ImeThemePreset.IosMinimal,
    val oneHanded: OneHandedMode = OneHandedMode.Off,
    val fuzzyFlags: Int = 0,
    val quickPhrases: List<String> = DefaultQuickPhrases,
    val nextWordPredictionEnabled: Boolean = true,
    val shuangpinHints: Boolean = true,
    val wholeFinals: Boolean = false,
    val finalHighlight: FinalHighlight = FinalHighlight.Theme,
) {
    val fullPinyin: Boolean get() = chineseMode == ChineseInputMode.QwertyQuanpin
}

data class SchemeKeyHints(val digits: List<Row>) {
    data class Row(val initials: String, val finals: String)
}

data class KeyboardUiState(
    val composition: Composition = Composition(),
    val predictions: List<String> = emptyList(),
    val settings: KeyboardSettings = KeyboardSettings(),
    val enterLabel: String = "换行",
    val allowChinese: Boolean = true,
    val privateInput: Boolean = false,
    val voiceStatus: String = "",
    val voiceLevel: Int = 0,
    val voiceRecording: Boolean = false,
    val voiceError: Boolean = false,
    val schemeHints: SchemeKeyHints? = null,
    val aiModelActive: Boolean = false,
    val aiPromotedText: String? = null,
    val clipboardSuggestion: String? = null,
    val sessionId: Long = 0,
    val decoding: Boolean = false,
    val inputVersion: Long = 0,
    val predictionId: Long = 0,
    val notice: String = "",
    val noticeId: Long = 0,
    // Language of the last typing panel, retained through number/edit/phrase panels.
    val englishSymbols: Boolean = false,
)

enum class UtilityKind { Comma, Period, Clear, Split }

// Opaque, session-bound handle. The keyboard view never receives editor text.
fun interface MixedPosition { fun isCurrent(): Boolean }

sealed interface KeyboardAction {
    data class Utility(val kind: UtilityKind, val version: Long, val mode: ChineseInputMode) : KeyboardAction
    data class Pinyin(val letter: Char) : KeyboardAction
    data class Mixed(val value: String, val position: MixedPosition? = null) : KeyboardAction
    data class SetMode(val mode: ChineseInputMode) : KeyboardAction
    data class SetOneHanded(val mode: OneHandedMode) : KeyboardAction
    data object OpenSettings : KeyboardAction
    data object DismissKeyboard : KeyboardAction
    data class Digit(val value: Int) : KeyboardAction
    data class Text(val value: String, val cursorInsidePair: Boolean = false, val verbatim: Boolean = false) : KeyboardAction
    data class Select(val index: Int, val candidate: Candidate, val version: Long? = null) : KeyboardAction
    data class DismissPredictions(val id: Long) : KeyboardAction
    data class SelectPrediction(val text: String, val id: Long = 0) : KeyboardAction
    data class Lock(val choice: PinyinChoice) : KeyboardAction
    data class FocusSlot(val index: Int) : KeyboardAction
    data class Pin(val candidate: Candidate) : KeyboardAction
    data class Block(val candidate: Candidate) : KeyboardAction
    data class Cursor(val delta: Int) : KeyboardAction
    data class EditCommand(val kind: EditKind) : KeyboardAction
    data object PasteClipboard : KeyboardAction
    data object DismissClipboard : KeyboardAction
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
