package org.zacard.migalaime.asr

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DictationPcmTest {
    @Test fun coldStartAndSecondSegmentRecoverOriginalSamples() {
        val pcm = DictationPcm()
        val audio = ShortArray(130_000) { (it % 31_000).toShort() }
        pcm.append(audio.copyOfRange(0, 68_000))
        assertArrayEquals(audio.scaled(0, 57_248), pcm.take(7_776, 49_472), 0f)
        pcm.append(audio.copyOfRange(68_000, audio.size))
        assertArrayEquals(audio.scaled(69_984, 123_808), pcm.take(89_184, 34_624), 0f)
        pcm.clear()
        pcm.append(audio.copyOf(50_628))
        assertArrayEquals(audio.scaled(0, 50_628), pcm.take(3_680, 46_948), 0f)
    }

    @Test fun adjacentSegmentsAndDetectorResetDoNotResubmitSamples() {
        val pcm = DictationPcm(rate = 10)
        val audio = ShortArray(290) { it.toShort() }
        pcm.append(audio)
        assertArrayEquals(audio.scaled(0, 40), pcm.take(5, 35), 0f)
        assertArrayEquals(audio.scaled(40, 80), pcm.take(45, 35), 0f)
        assertEquals(0, pcm.take(45, 35).size)
        assertFalse(pcm.observeSpeech(true))
        pcm.append(ShortArray(200))
        assertTrue(pcm.observeSpeech(true))
        pcm.detectorReset()
        val next = ShortArray(30) { (1000 + it).toShort() }
        pcm.append(next)
        assertArrayEquals(next.scaled(0, 30), pcm.take(6, 24), 0f)
    }

    @Test fun wrapKeepsAvailableSamplesAndSilenceDoesNotTriggerCut() {
        val pcm = DictationPcm(rate = 10)
        val audio = ShortArray(700) { it.toShort() }
        pcm.append(audio)
        assertFalse(pcm.observeSpeech(false))
        assertEquals(0, pcm.take(100, 30).size)
        assertArrayEquals(audio.scaled(400, 430), pcm.take(410, 20), 0f)
    }

    private fun ShortArray.scaled(start: Int, end: Int) = FloatArray(end - start) { this[start + it] / 32768f }
}
