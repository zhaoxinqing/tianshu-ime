package org.zacard.migalaime.asr

/** PCM and Silero share a sample clock from the start of the dictation session. */
internal class DictationPcm(private val rate: Int = VOICE_RATE) {
    private val preRoll = rate * 6 / 5 // 1.2 seconds, including Silero's onset delay.
    private val ring = ShortArray(rate * (MAX_UTTERANCE_SECONDS + 5))
    var end = 0L
        private set
    private var decodedThrough = 0L
    private var speechObservedAt: Long? = null

    fun append(samples: ShortArray) {
        for (sample in samples) {
            ring[(end % ring.size).toInt()] = sample
            end++
        }
    }

    fun observeSpeech(active: Boolean): Boolean {
        if (!active) {
            speechObservedAt = null
            return false
        }
        val onset = speechObservedAt ?: end.also { speechObservedAt = it }
        return end - onset >= rate.toLong() * DICTATION_SEGMENT_SECONDS
    }

    fun take(start: Long, length: Int): FloatArray {
        if (length <= 0) return FloatArray(0)
        val segmentEnd = (start + length).coerceAtMost(end)
        val earliest = maxOf(decodedThrough, end - ring.size)
        val first = maxOf(earliest, start - preRoll)
        if (segmentEnd <= first) return FloatArray(0)
        decodedThrough = segmentEnd
        val samples = FloatArray((segmentEnd - first).toInt()) { index ->
            ring[((first + index) % ring.size).toInt()] / 32768f
        }
        // A continuation can consist entirely of digital silence during Silero's hangover.
        return if (samples.any { it != 0f }) samples else FloatArray(0)
    }

    fun restartSpeechClock() {
        speechObservedAt = null
    }

    fun clear() {
        ring.fill(0)
        end = 0
        decodedThrough = 0
        speechObservedAt = null
    }
}
