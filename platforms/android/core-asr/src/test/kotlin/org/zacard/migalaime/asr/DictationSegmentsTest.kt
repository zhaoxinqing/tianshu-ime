package org.zacard.migalaime.asr

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class DictationSegmentsTest {
    @Test fun forcedSplitKeepsTailAtEofOrNaturalEndWithoutOverlap() {
        for (onset in listOf(1600, 4000, 8800)) {
            for (padded in listOf(false, true)) {
                val cut = onset + FORCE_INTERVAL
                val audio = voiced(cut + 6400) + ShortArray(if (padded) 16_000 else 0)
                val replay = Replay()
                replay.forceFirst(audio, onset)
                replay.feed(audio, cut + 6400)
                val tailEnd = if (padded) cut + 7584 else audio.size
                if (padded) replay.detector.endNaturally(cut, tailEnd)
                else replay.detector.onFlush = DictationSegments.Detection(cut.toLong(), 6400)
                replay.feed(audio, audio.size)
                replay.session.finish()

                assertEquals(2, replay.detector.flushes)
                replay.assertRanges(audio, 0 until cut, cut until tailEnd)
            }
        }
    }

    @Test fun finishRecoversSubwindowTailButSkipsDigitalSilence() {
        val cut = 8800 + FORCE_INTERVAL
        for (tail in listOf(ShortArray(0), voiced(320), ShortArray(320), ShortArray(1600))) {
            val audio = voiced(cut) + tail
            val replay = Replay()
            replay.forceFirst(audio, 8800)
            replay.feed(audio, audio.size)
            if (tail.size == 1600) replay.detector.onFlush = DictationSegments.Detection(cut.toLong(), 1600)
            replay.session.finish()
            replay.session.finish()
            if (tail.any { it.toInt() != 0 }) replay.assertRanges(audio, 0 until cut, cut until audio.size)
            else replay.assertRanges(audio, 0 until cut)
        }
    }

    @Test fun continuousSpeechCanForceSplitMultipleTimesOnOneClock() {
        val first = 8800 + FORCE_INTERVAL
        val second = first + FRAME + FORCE_INTERVAL
        val audio = voiced(second + 6400)
        val replay = Replay()
        replay.forceFirst(audio, 8800)
        replay.feed(audio, second - FRAME)
        replay.detector.onFlush = DictationSegments.Detection(first.toLong(), second - first)
        replay.feed(audio, second)
        replay.feed(audio, audio.size)
        replay.detector.onFlush = DictationSegments.Detection(second.toLong(), audio.size - second)
        replay.session.finish()

        assertEquals(3, replay.detector.flushes)
        replay.assertRanges(audio, 0 until first, first until second, second until audio.size)
        assertTrue(replay.recognized.all { it.size <= (MAX_UTTERANCE_SECONDS + 5) * VOICE_RATE })
    }

    @Test fun naturalSegmentsAndSilenceUseTheSamePcmPath() {
        val audio = voiced(48_000)
        val replay = Replay()
        replay.detector.endNaturally(4000, 20_000)
        replay.feed(audio, 20_000)
        replay.detector.endNaturally(26_000, 42_000)
        replay.feed(audio, audio.size)
        replay.session.finish()
        replay.assertRanges(audio, 0 until 20_000, 20_000 until 42_000)

        val silence = ShortArray(400_000)
        val quietReplay = Replay()
        quietReplay.feed(silence, silence.size)
        quietReplay.session.finish()
        assertTrue(quietReplay.recognized.isEmpty())
        assertEquals(1, quietReplay.detector.flushes)
    }

    private class Replay {
        val detector = TestDetector()
        val recognized = mutableListOf<FloatArray>()
        val session = DictationSegments(detector, { recognized.add(it) })
        private var position = 0

        fun feed(audio: ShortArray, end: Int) {
            while (position < end) {
                val next = minOf(end, position + FRAME)
                session.append(audio.copyOfRange(position, next))
                position = next
            }
        }

        fun forceFirst(audio: ShortArray, onset: Int) {
            val cut = onset + FORCE_INTERVAL
            feed(audio, onset - FRAME)
            detector.active = true
            feed(audio, cut - FRAME)
            detector.onFlush = DictationSegments.Detection(368, cut - 368)
            feed(audio, cut)
            assertEquals(1, detector.flushes)
        }

        fun assertRanges(audio: ShortArray, vararg ranges: IntRange) {
            assertEquals(ranges.size, recognized.size)
            ranges.forEachIndexed { index, range ->
                val expected = FloatArray(range.count()) { audio[range.first + it] / 32768f }
                assertArrayEquals(expected, recognized[index], 0f)
            }
        }
    }

    private class TestDetector : DictationSegments.Detector {
        private var at = 0L
        private var nextNatural: DictationSegments.Detection? = null
        private var ready: DictationSegments.Detection? = null
        var onFlush: DictationSegments.Detection? = null
        var active = false
        var flushes = 0

        override fun acceptWaveform(samples: FloatArray) {
            at += samples.size
            val natural = nextNatural ?: return
            if (at >= natural.start + natural.length) {
                active = false
                ready = natural
                nextNatural = null
            }
        }

        override fun isSpeechDetected() = active

        override fun flush() {
            flushes++
            ready = onFlush
            onFlush = null
        }

        override fun poll() = ready.also { ready = null }

        fun endNaturally(start: Int, end: Int) {
            nextNatural = DictationSegments.Detection(start.toLong(), end - start)
        }
    }

    private companion object {
        const val FRAME = 800
        const val FORCE_INTERVAL = VOICE_RATE * DICTATION_SEGMENT_SECONDS
        fun voiced(length: Int) = ShortArray(length) { (it % 32_767 + 1).toShort() }
    }
}
