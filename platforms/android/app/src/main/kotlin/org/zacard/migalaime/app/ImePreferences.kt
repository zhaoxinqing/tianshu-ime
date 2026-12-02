package org.zacard.migalaime.app

import android.content.Context
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.KeyboardSettings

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
        return KeyboardSettings(
            showKeyHints = preferences.getBoolean(ShowKeyHints, true),
            haptics = preferences.getBoolean(Haptics, true),
            hapticStrength = preferences.getInt(HapticStrength, 2).coerceIn(1, 3),
            heightPercent = preferences.getInt(HeightPercent, 100).coerceIn(75, 130),
            hapticDurationMillis = preferences.getInt(HapticDuration, 0).coerceIn(0, 50),
            chineseMode = mode,
            neuralRerankEnabled = preferences.getBoolean(NeuralRerank, true),
        )
    }

    fun setChineseMode(mode: ChineseInputMode) {
        preferences.edit()
            .putInt(ChineseMode, mode.nativeCode)
            .putBoolean(FullPinyin, mode == ChineseInputMode.QwertyQuanpin)
            .apply()
    }

    companion object {
        const val ChineseMode = "chineseMode"
        const val FullPinyin = "fullPinyin"
        const val NeuralRerank = "neuralRerankEnabled"
        const val ShowKeyHints = "showKeyHints"
        const val Haptics = "haptics"
        const val HapticStrength = "hapticStrength"
        const val HeightPercent = "heightPercent"
        const val HapticDuration = "hapticDurationMillis"
    }
}
