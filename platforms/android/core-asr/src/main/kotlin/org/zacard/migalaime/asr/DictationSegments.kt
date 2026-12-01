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
        if (samples.isEmpty()) return
        // The segment at the cut can inherit Silero's hangover without a fresh speech decision.
        if (start == forcedAt && !hasContinuationSpeech(samples)) return
        recognize(samples)
    }

    private fun hasContinuationSpeech(samples: FloatArray): Boolean {
        var previousWindowQualified = false
        for (start in 0..samples.size - CONTINUATION_WINDOW step CONTINUATION_WINDOW) {
            var sum = 0.0
            var power = 0.0
            var differencePower = 0.0
            var secondDifferencePower = 0.0
            var previous = samples[start].toDouble()
            var previousDifference = 0.0
            for (index in start until start + CONTINUATION_WINDOW) {
                val sample = samples[index].toDouble()
                sum += sample
                power += sample * sample
                val difference = sample - previous
                if (index > start) differencePower += difference * difference
                if (index > start + 1) {
                    val secondDifference = difference - previousDifference
                    secondDifferencePower += secondDifference * secondDifference
                }
                previous = sample
                previousDifference = difference
            }
            val acPower = (power - sum * sum / CONTINUATION_WINDOW) / CONTINUATION_WINDOW
            val slopePower = differencePower / (CONTINUATION_WINDOW - 1)
            val curvaturePower = secondDifferencePower / (CONTINUATION_WINDOW - 2)
            // Ignore near-silence, slowly varying hum, and uncorrelated broadband noise.
            // Differences stay inside each window so a jump at the splice cannot qualify it.
            val qualifies = acPower >= MIN_CONTINUATION_POWER &&
                slopePower >= acPower * MIN_SLOPE_POWER_RATIO &&
                curvaturePower <= slopePower * MAX_CURVATURE_POWER_RATIO
            if (qualifies && previousWindowQualified) return true
            previousWindowQualified = qualifies
        }
        return false
    }

    private companion object {
        const val SILERO_MAX_WINDOW = SILERO_WINDOW_SHIFT + 64 // v5 includes 64 overlap samples.
        const val CONTINUATION_WINDOW = VOICE_RATE / 100 // 10 ms.
        const val MIN_CONTINUATION_POWER = 1.0 / (1024 * 1024) // 32 PCM16 RMS.
        const val MIN_SLOPE_POWER_RATIO = .07 * .07 // Reject slowly varying tones.
        const val MAX_CURVATURE_POWER_RATIO = 1.6 * 1.6 // White noise approaches 3.
    }
}
