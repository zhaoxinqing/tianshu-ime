package org.zacard.migalaime.spi

data class ImeThemeTokens(val background: Long, val foreground: Long, val accent: Long, val keyRadiusDp: Float, val fontScale: Float)
data class KeyboardFrame(val left: Float, val top: Float, val right: Float, val bottom: Float)
interface KeyboardPanelProvider { val panelId: String; fun render(): Any }
interface InputScheme { val schemeId: String; fun encode(syllable: String): String }
interface CandidateFilter { fun filter(candidates: List<String>): List<String> }
interface AsrEngineProvider { suspend fun transcribe(pcm16: ShortArray, sampleRate: Int): String }
interface AsrPostProcessor { fun process(text: String): String }
interface KeyboardFrameTransformer { fun transform(frame: KeyboardFrame): KeyboardFrame }
