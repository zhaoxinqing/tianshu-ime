package org.zacard.migalaime.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 35])
class ImePreferencesTest {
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
