package org.zacard.migalaime.app

import android.content.Context
import org.zacard.migalaime.spi.KeyboardSettings

internal class ImePreferences(context: Context) {
    val preferences = context.getSharedPreferences("keyboard", Context.MODE_PRIVATE)

    fun settings() = KeyboardSettings(
        showKeyHints = preferences.getBoolean(ShowKeyHints, true),
        haptics = preferences.getBoolean(Haptics, true),
        hapticStrength = preferences.getInt(HapticStrength, 2).coerceIn(1, 3),
        heightPercent = preferences.getInt(HeightPercent, 100).coerceIn(75, 130),
        hapticDurationMillis = preferences.getInt(HapticDuration, 0).coerceIn(0, 50),
    )

    companion object {
        const val ShowKeyHints = "showKeyHints"
        const val Haptics = "haptics"
        const val HapticStrength = "hapticStrength"
        const val HeightPercent = "heightPercent"
        const val HapticDuration = "hapticDurationMillis"
    }
}
