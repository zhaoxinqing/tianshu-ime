package org.zacard.migalaime.asr

import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.OfflineSenseVoiceModelConfig
import com.k2fsa.sherpa.onnx.OfflineWhisperModelConfig
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig
import org.zacard.migalaime.spi.AsrEngineProvider
import org.zacard.migalaime.spi.AsrMode
import java.io.File

const val VOICE_RATE = 16000
const val MAX_UTTERANCE_SECONDS = 25

/** All calls are confined to a single inference worker. */
class SherpaEngine : AsrEngineProvider {
    private var recognizer: OfflineRecognizer? = null
    private var vad: Vad? = null
    private var segment: ((String) -> Unit)? = null
    private var mode = AsrMode.Dictation
    private var hold = FloatArray(0)
    private var held = 0
    private var heardSpeech = false
    private var energyFrames = 0
    private var vadScratch = FloatArray(0)
    private var dictation: DictationSegments? = null

    override fun load(modelDirectory: File) {
        close()
        fun path(name: String) = modelDirectory.resolve(name).absolutePath
        val model = OfflineModelConfig(tokens = path("tokens.txt"), numThreads = 2, provider = "cpu", debug = false)
        when (VoiceModels.family(modelDirectory)) {
            "SenseVoice" -> model.senseVoice = OfflineSenseVoiceModelConfig(model = path("model.int8.onnx"),
                language = "auto", useInverseTextNormalization = true)
            "Whisper" -> model.whisper = OfflineWhisperModelConfig(encoder = path("encoder.int8.onnx"),
                decoder = path("decoder.int8.onnx"), task = "transcribe")
        }
        recognizer = OfflineRecognizer(config = OfflineRecognizerConfig(modelConfig = model))
        try {
            vad = Vad(config = VadModelConfig(sileroVadModelConfig = SileroVadModelConfig(
                model = path("silero_vad.onnx"), minSilenceDuration = .55f,
                windowSize = SILERO_WINDOW_SHIFT, maxSpeechDuration = DICTATION_SEGMENT_SECONDS.toFloat(),
            )))
        } catch (failure: Throwable) {
            close()
            throw failure
        }
    }

    fun selfTest() {
        val silence = FloatArray(VOICE_RATE)
        decode(silence)
        checkNotNull(vad).apply { acceptWaveform(silence); flush(); reset() }
    }

    override fun start(mode: AsrMode, onSegment: (String) -> Unit) {
        checkNotNull(recognizer)
        cancel()
        this.mode = mode
        segment = onSegment
        if (mode == AsrMode.PushToTalk) hold = FloatArray(VOICE_RATE * MAX_UTTERANCE_SECONDS)
        else dictation = DictationSegments(SherpaDetector(checkNotNull(vad)), ::recognizeSegment)
    }

    override fun append(samples: ShortArray) {
        if (segment == null) return
        if (mode == AsrMode.PushToTalk) {
            val count = minOf(samples.size, hold.size - held)
            if (count <= 0) return
            if (vadScratch.size != count) vadScratch = FloatArray(count)
            var sumSq = 0.0
            for (i in 0 until count) {
                val sample = samples[i] / 32768f
                hold[held + i] = sample
                vadScratch[i] = sample
                sumSq += sample * sample
            }
            if (sumSq / count >= PTT_MIN_FRAME_POWER) energyFrames++
            checkNotNull(vad).apply {
                acceptWaveform(vadScratch)
                while (!empty()) { heardSpeech = true; pop() }
            }
            held += count
        } else {
            checkNotNull(dictation).append(samples)
        }
    }

    override fun finish(): String = try {
        if (mode == AsrMode.PushToTalk) {
            if (held == 0) "" else {
                val audio = hold.copyOf(held)
                val detector = checkNotNull(vad)
                detector.flush()
                // Fallback to RMS speech energy so short/soft Push-to-Talk utterances ("好的"/"嗯") are never dropped.
                if (heardSpeech || !detector.empty() || energyFrames >= 2) decode(audio) else ""
            }
        } else {
            dictation?.finish()
            ""
        }
    } finally {
        cancel()
    }

    private fun recognizeSegment(samples: FloatArray) {
        val text = decode(samples)
        if (text.isNotBlank()) segment?.invoke(text)
    }

    private fun decode(samples: FloatArray): String {
        val engine = checkNotNull(recognizer)
        val stream = engine.createStream()
        return try {
            stream.acceptWaveform(samples, VOICE_RATE)
            engine.decode(stream)
            engine.getResult(stream).text.trim()
        } finally {
            stream.release()
        }
    }

    override fun cancel() {
        segment = null
        hold = FloatArray(0)
        held = 0
        heardSpeech = false
        energyFrames = 0
        vadScratch = FloatArray(0)
        dictation?.clear()
        dictation = null
        vad?.reset()
    }

    companion object {
        // ~128 PCM16 RMS threshold for short Push-to-Talk speech fallback.
        private const val PTT_MIN_FRAME_POWER = 1.6e-5
    }

    override fun close() {
        cancel()
        vad?.release()
        vad = null
        recognizer?.release()
        recognizer = null
    }

    private class SherpaDetector(private val vad: Vad) : DictationSegments.Detector {
        override fun acceptWaveform(samples: FloatArray) = vad.acceptWaveform(samples)
        override fun isSpeechDetected() = vad.isSpeechDetected()
        override fun flush() = vad.flush()

        override fun poll(): DictationSegments.Detection? {
            if (vad.empty()) return null
            val detected = vad.front()
            vad.pop()
            return DictationSegments.Detection(detected.start, detected.samples.size)
        }
    }
}
