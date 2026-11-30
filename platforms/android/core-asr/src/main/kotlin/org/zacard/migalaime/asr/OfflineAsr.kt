package org.zacard.migalaime.asr

import org.zacard.migalaime.spi.AsrEngineProvider

class OfflineAsrProvider : AsrEngineProvider {
    override suspend fun transcribe(pcm16: ShortArray, sampleRate: Int): String = ""
}
