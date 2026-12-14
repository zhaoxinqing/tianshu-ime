package org.zacard.migalaime.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.FinalHighlight
import org.robolectric.Robolectric
import org.robolectric.shadows.ShadowAlertDialog
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 35])
class ImePreferencesTest {
    @Test fun hintControlsPreserveModeAndColor() {
        val app = RuntimeEnvironment.getApplication()
        val prefs = ImePreferences(app)
        assertFalse(prefs.settings().wholeFinals)
        assertEquals(FinalHighlight.Theme, prefs.settings().finalHighlight)
        prefs.preferences.edit().putString(ImePreferences.WholeFinals, "invalid").putInt(ImePreferences.HighlightColor, 9).apply()
        assertFalse(prefs.settings().wholeFinals)
        assertEquals(FinalHighlight.Theme, prefs.settings().finalHighlight)
        prefs.setChineseMode(ChineseInputMode.FourteenXiaohe)
        val controller = Robolectric.buildActivity(MainActivity::class.java).setup()
        val whole = ReflectionHelpers.getField<android.widget.Switch>(controller.get(), "wholeFinalsToggle")
        val hints = ReflectionHelpers.getField<android.widget.Switch>(controller.get(), "shuangpinToggle")
        val button = ReflectionHelpers.getField<android.widget.Button>(controller.get(), "highlightButton")
        whole.performClick()
        for (color in FinalHighlight.entries) {
            button.performClick()
            val list = ShadowAlertDialog.getLatestAlertDialog().listView
            assertEquals(prefs.settings().finalHighlight.ordinal, list.checkedItemPosition)
            assertEquals(true, list.adapter.getItem(color.ordinal).toString().contains(color.label))
            list.performItemClick(null, color.ordinal, color.ordinal.toLong())
            assertEquals(color, ImePreferences(app).settings().finalHighlight)
        }
        hints.performClick()
        assertEquals(android.view.View.GONE, whole.visibility)
        hints.performClick()
        assertEquals(android.view.View.VISIBLE, button.visibility)
        controller.recreate()
        val restored = ImePreferences(app).settings()
        assertEquals(true, restored.wholeFinals)
        assertEquals(FinalHighlight.Rose, restored.finalHighlight)
        assertEquals(ChineseInputMode.FourteenXiaohe, restored.chineseMode)
        controller.pause().stop().destroy()
    }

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
