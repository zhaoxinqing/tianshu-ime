package org.zacard.migalaime.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.ChineseInputMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 35])
class ImePreferencesTest {
    @Test fun legacyPanelAndIndependentShuangpinOptOut() {
        val app = RuntimeEnvironment.getApplication()
        val prefs = ImePreferences(app)
        prefs.preferences.edit().putBoolean(ImePreferences.FullPinyin, true)
            .putBoolean(ImePreferences.ShowKeyHints, false).apply()
        assertEquals(ChineseInputMode.QwertyQuanpin, prefs.settings().chineseMode)
        prefs.setChineseMode(prefs.lastShuangpin())
        assertEquals(ChineseInputMode.Xiaohe, prefs.settings().chineseMode)
        assertEquals(true, prefs.settings().shuangpinHints)
        prefs.toggleShuangpinHints()
        prefs.setChineseMode(ChineseInputMode.SmartABC)
        prefs.setChineseMode(ChineseInputMode.QwertyQuanpin)
        prefs.setChineseMode(ImePreferences(app).lastShuangpin())
        val restored = ImePreferences(app).settings()
        assertEquals(ChineseInputMode.SmartABC, restored.chineseMode)
        assertFalse(restored.shuangpinHints)
        assertFalse(restored.showKeyHints)
    }

    @Test fun legacyStrengthAndDisabledSwitchSurviveAddingCustomDuration() {
        val settings = ImePreferences(RuntimeEnvironment.getApplication())
        val stored = settings.preferences
        stored.edit().putInt(ImePreferences.HapticStrength, 1).putBoolean(ImePreferences.Haptics, false).apply()
        assertEquals(0, settings.settings().hapticDurationMillis)
        assertEquals(1, settings.settings().hapticStrength)
        assertFalse(settings.settings().haptics)

        stored.edit().putInt(ImePreferences.HapticDuration, 17).apply()
        assertEquals(17, settings.settings().hapticDurationMillis)
        assertEquals(1, settings.settings().hapticStrength)
        assertFalse(settings.settings().haptics)
    }
}
