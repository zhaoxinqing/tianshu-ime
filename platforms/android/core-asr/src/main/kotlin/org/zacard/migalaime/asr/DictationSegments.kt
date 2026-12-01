package org.zacard.migalaime.asr

internal const val DICTATION_SEGMENT_SECONDS = 20
internal const val SILERO_WINDOW_SHIFT = 512

internal class DictationSegments(
    private val detector: Detector,
    private val recognize: (FloatArray) -> Unit,
    private val pcm: DictationPcm = DictationPcm(),
) {
    interface Detector {
        fun acceptWaveform(samples: FloatArray)
        fun isSpeechDetected(): Boolean
        fun flush()
        fun poll(): Detection?
    }

    data class Detection(val start: Long, val length: Int)

    private var forcedAt: Long? = null

    fun append(samples: ShortArray) {
        pcm.append(samples)
        detector.acceptWaveform(FloatArray(samples.size) { samples[it] / 32768f })
        drain()
        if (pcm.observeSpeech(detector.isSpeechDetected())) {
            // Sherpa 2.0.3 flush consumes the segment and preserves Silero's speech
            // state and sample clock. Resetting here would require another speech onset.
            detector.flush()
            drain()
            forcedAt = pcm.end
            pcm.restartSpeechClock()
        }
    }

    fun finish() {
        detector.flush()
        drain()
        val cut = forcedAt ?: return
        val remaining = pcm.end - cut
        // Flush has no segment to publish if EOF arrives before a full Silero window
        // after a forced split. A confirmed continuation can supply this short remainder.
        if (remaining in 1 until SILERO_MAX_WINDOW.toLong()) {
            deliver(cut, remaining.toInt())
        }
    }

    fun clear() {
        forcedAt = null
        pcm.clear()
    }

    private fun drain() {
        while (true) {
            val detected = detector.poll() ?: return
            deliver(detected.start, detected.length)
        }
    }

    private fun deliver(start: Long, length: Int) {
        val samples = pcm.take(start, length)
        if (samples.isNotEmpty()) recognize(samples)
    }

    private companion object {
        const val SILERO_MAX_WINDOW = SILERO_WINDOW_SHIFT + 64 // v5 includes 64 overlap samples.
    }
}
