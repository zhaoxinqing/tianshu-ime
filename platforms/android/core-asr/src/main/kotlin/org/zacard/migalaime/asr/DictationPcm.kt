package org.zacard.migalaime.asr

/** PCM and Silero use the same session-relative sample clock between detector resets. */
internal class DictationPcm(private val rate: Int = VOICE_RATE) {
    private val preRoll = rate * 6 / 5 // 1.2 seconds, including Silero's onset delay.
    private val ring = ShortArray(rate * (MAX_UTTERANCE_SECONDS + 5))
    var end = 0L
        private set
    private var decodedThrough = 0L
    private var detectorOrigin = 0L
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
        return end - onset >= rate * 20L
    }

    fun take(start: Long, length: Int): FloatArray {
        val segmentStart = detectorOrigin + start
        val segmentEnd = (segmentStart + length).coerceAtMost(end)
        val earliest = maxOf(detectorOrigin, decodedThrough, end - ring.size)
        val first = maxOf(earliest, segmentStart - preRoll)
        if (segmentEnd <= first) return FloatArray(0)
        decodedThrough = segmentEnd
        return FloatArray((segmentEnd - first).toInt()) { index ->
            ring[((first + index) % ring.size).toInt()] / 32768f
        }
    }

    fun detectorReset() {
        detectorOrigin = end
        speechObservedAt = null
    }

    fun clear() {
        ring.fill(0)
        end = 0
        decodedThrough = 0
        detectorOrigin = 0
        speechObservedAt = null
    }
}
