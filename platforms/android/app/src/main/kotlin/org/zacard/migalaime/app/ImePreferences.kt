package org.zacard.migalaime.app

import android.content.Context
import org.json.JSONArray
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.FinalHighlight
import org.zacard.migalaime.spi.DefaultQuickPhrases
import org.zacard.migalaime.spi.ImeThemePreset
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.OneHandedMode

internal class ImePreferences(context: Context) {
    val preferences = context.getSharedPreferences("keyboard", Context.MODE_PRIVATE)

    fun settings(): KeyboardSettings {
        val mode = if (preferences.contains(ChineseMode)) {
            ChineseInputMode.fromCode(preferences.getInt(ChineseMode, ChineseInputMode.T9Shuangpin.nativeCode))
        } else if (preferences.getBoolean(FullPinyin, false)) {
            ChineseInputMode.QwertyQuanpin
        } else {
            ChineseInputMode.T9Shuangpin
        }
        val phrases = parsePhrases(preferences.getString(QuickPhrasesKey, null))
        val color = runCatching { preferences.getString(HighlightColor, null) }.getOrNull()
        return KeyboardSettings(
            wholeFinals = runCatching { preferences.getBoolean(WholeFinals, false) }.getOrDefault(false),
            finalHighlight = FinalHighlight.entries.firstOrNull { it.name == color } ?: FinalHighlight.Theme,
            showKeyHints = preferences.getBoolean(ShowKeyHints, true),
            shuangpinHints = preferences.getBoolean(ShuangpinHints, true),
            haptics = preferences.getBoolean(Haptics, true),
            hapticStrength = preferences.getInt(HapticStrength, 2).coerceIn(1, 3),
            heightPercent = preferences.getInt(HeightPercent, 100).coerceIn(75, 130),
            hapticDurationMillis = preferences.getInt(HapticDuration, 0).coerceIn(0, 50),
            chineseMode = mode,
            neuralRerankEnabled = preferences.getBoolean(NeuralRerank, true),
            nextWordPredictionEnabled = preferences.getBoolean(NextWordPrediction, true),
            themePreset = ImeThemePreset.fromId(preferences.getString(ThemePreset, ImeThemePreset.IosMinimal.id)),
            oneHanded = OneHandedMode.fromCode(preferences.getInt(OneHanded, 0)),
            fuzzyFlags = preferences.getInt(FuzzyPinyin, 0),
            quickPhrases = phrases,
        )
    }

    fun setChineseMode(mode: ChineseInputMode) {
        preferences.edit()
            .apply { if (mode.isLetterShuangpin) putInt(LastShuangpin, mode.baseProfile.nativeCode) }
            .putInt(ChineseMode, mode.nativeCode)
            .putBoolean(FullPinyin, mode == ChineseInputMode.QwertyQuanpin)
            .apply()
    }

    fun lastShuangpin(): ChineseInputMode = ChineseInputMode.fromCode(
        preferences.getInt(LastShuangpin, ChineseInputMode.Xiaohe.nativeCode)
    ).takeIf { it.isShuangpin26 } ?: ChineseInputMode.Xiaohe

    fun toggleShuangpinHints() {
        preferences.edit().putBoolean(ShuangpinHints, !settings().shuangpinHints).apply()
    }

    fun setThemePreset(preset: ImeThemePreset) {
        preferences.edit().putString(ThemePreset, preset.id).apply()
    }

    fun setOneHanded(mode: OneHandedMode) {
        preferences.edit().putInt(OneHanded, mode.code).apply()
    }

    fun setFuzzyFlags(flags: Int) {
        preferences.edit().putInt(FuzzyPinyin, flags).apply()
    }

    fun setQuickPhrases(phrases: List<String>) {
        val cleaned = phrases.map { it.trim() }.filter { it.isNotEmpty() }.take(30)
        val arr = JSONArray().apply { cleaned.forEach { put(it) } }
        preferences.edit().putString(QuickPhrasesKey, arr.toString()).apply()
    }

    private fun parsePhrases(raw: String?): List<String> {
        if (raw == null) return DefaultQuickPhrases
        return runCatching {
            val arr = JSONArray(raw)
            buildList {
                for (i in 0 until arr.length()) {
                    val v = arr.optString(i, "").trim()
                    if (v.isNotEmpty()) add(v)
                }
            }.ifEmpty { DefaultQuickPhrases }
        }.getOrElse { DefaultQuickPhrases }
    }

    companion object {
        const val ChineseMode = "chineseMode"
        const val WholeFinals = "wholeFinals"
        const val HighlightColor = "finalHighlight"
        const val ShuangpinHints = "shuangpinHints"
        private const val LastShuangpin = "lastShuangpin"
        const val FullPinyin = "fullPinyin"
        const val NeuralRerank = "neuralRerankEnabled"
        const val NextWordPrediction = "nextWordPredictionEnabled"
        const val ThemePreset = "themePreset"
        const val OneHanded = "oneHandedMode"
        const val FuzzyPinyin = "fuzzyFlags"
        const val QuickPhrasesKey = "quickPhrasesJson"
        const val ShowKeyHints = "showKeyHints"
        const val Haptics = "haptics"
        const val HapticStrength = "hapticStrength"
        const val HeightPercent = "heightPercent"
        const val HapticDuration = "hapticDurationMillis"
    }
}
