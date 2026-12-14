package org.zacard.migalaime.spi

import android.content.Context
import android.view.View
import java.io.File
import java.io.Closeable

data class ImeThemeTokens(
    val background: String,
    val foreground: String,
    val accent: String,
    val keyRadiusDp: Float,
    val fontScale: Float,
    val keyElevationDp: Float,
    val keyShadowColor: String,
)

data class KeyboardFrame(val left: Float, val top: Float, val right: Float, val bottom: Float)

interface KeyboardPanelProvider {
    val panelId: String
    fun createView(context: Context, theme: ImeThemeTokens, onAction: (KeyboardAction) -> Unit): KeyboardPanelView
}

abstract class KeyboardPanelView(context: Context) : View(context) {
    var captureCandidatePosition: (() -> (() -> Boolean))? = null
    var captureMixedPosition: () -> MixedPosition? = { null }
    var beginCursorDrag: () -> ((Int) -> Boolean)? = { null }
    open fun finishInputView() = Unit
    abstract fun render(state: KeyboardUiState)
}

interface InputScheme {
    val schemeId: String
    fun encode(syllable: String): String?
    fun decode(digits: String): List<String>
}

fun interface CandidateFilter { fun filter(candidates: List<String>): List<String> }

fun interface ContextualReranker {
    fun rerank(committedContext: String, candidates: List<Candidate>): List<Candidate>
}

enum class AsrMode { Dictation, PushToTalk }

interface AsrEngineProvider : Closeable {
    // Execute on the inference worker. append and finish deliver segments on that worker.
    fun load(modelDirectory: File)
    fun start(mode: AsrMode, onSegment: (String) -> Unit)
    fun append(samples: ShortArray)
    fun finish(): String
    fun cancel()
}

fun interface AsrPostProcessor { suspend fun process(text: String, hotwords: List<String>): String }

fun interface KeyboardFrameTransformer {
    fun transform(frame: KeyboardFrame, available: KeyboardFrame): KeyboardFrame
}
