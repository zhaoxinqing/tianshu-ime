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
    private var dictation: DictationPcm? = null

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
                model = path("silero_vad.onnx"), minSilenceDuration = .55f, maxSpeechDuration = 20f,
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
        else dictation = DictationPcm()
    }

    override fun append(samples: ShortArray) {
        if (segment == null) return
        if (mode == AsrMode.PushToTalk) {
            val count = minOf(samples.size, hold.size - held)
            for (i in 0 until count) hold[held + i] = samples[i] / 32768f
            checkNotNull(vad).apply {
                acceptWaveform(FloatArray(count) { hold[held + it] })
                while (!empty()) { heardSpeech = true; pop() }
            }
            held += count
        } else {
            val pcm = checkNotNull(dictation)
            val detector = checkNotNull(vad)
            pcm.append(samples)
            detector.acceptWaveform(FloatArray(samples.size) { samples[it] / 32768f })
            drainSegments()
            if (pcm.observeSpeech(detector.isSpeechDetected())) {
                detector.flush()
                drainSegments()
                detector.reset()
                pcm.detectorReset()
            }
        }
    }

    override fun finish(): String = try {
        if (mode == AsrMode.PushToTalk) {
            if (held == 0) "" else {
                val audio = hold.copyOf(held)
                val detector = checkNotNull(vad)
                detector.flush()
                if (heardSpeech || !detector.empty()) decode(audio) else ""
            }
        } else {
            checkNotNull(vad).flush()
            drainSegments()
            ""
        }
    } finally {
        cancel()
    }

    private fun drainSegments() {
        val detector = checkNotNull(vad)
        while (!detector.empty()) {
            val detected = detector.front()
            detector.pop()
            val samples = checkNotNull(dictation).take(detected.start, detected.samples.size)
            if (samples.isEmpty()) continue
            val text = decode(samples)
            if (text.isNotBlank()) segment?.invoke(text)
        }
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
        dictation?.clear()
        dictation = null
        vad?.reset()
    }

    override fun close() {
        cancel()
        vad?.release()
        vad = null
        recognizer?.release()
        recognizer = null
    }
}
