package org.zacard.migalaime.app

import android.content.Context
import android.view.ViewGroup
import org.zacard.migalaime.spi.MixedPosition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardFrame
import org.zacard.migalaime.spi.KeyboardFrameTransformer
import org.zacard.migalaime.spi.KeyboardPanelProvider
import org.zacard.migalaime.spi.KeyboardPanelView
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.ui.KEYBOARD_BODY_DP
import org.zacard.migalaime.ui.KEYBOARD_HEADER_DP
import org.zacard.migalaime.ui.keyboardTheme
import kotlin.math.roundToInt

internal class KeyboardHost(
    context: Context,
    providers: List<KeyboardPanelProvider>,
    private val onAction: (KeyboardAction) -> Unit,
    private val captureCandidatePosition: (() -> (() -> Boolean))? = null,
    private val captureMixedPosition: () -> MixedPosition? = { null },
    private val beginCursorDrag: () -> ((Int) -> Boolean)? = { null },
    private val transformer: KeyboardFrameTransformer = KeyboardFrameTransformer { frame, _ -> frame },
) : ViewGroup(context) {
    private val panels = providers.associateBy { it.panelId }
    private var view: KeyboardPanelView? = null
    private var panelId = ""
    private var currentTheme = org.zacard.migalaime.spi.ImeThemePreset.IosMinimal
    private var heightPercent = 100
    private var frame = KeyboardFrame(0f, 0f, 0f, 0f)

    fun render(panel: String, state: KeyboardUiState) {
        if (panelId != panel || currentTheme != state.settings.themePreset || view == null) {
            val provider = checkNotNull(panels[panel]) { "Unknown keyboard panel $panel" }
            view?.finishInputView()
            removeAllViews()
            currentTheme = state.settings.themePreset
            view = provider.createView(context, keyboardTheme(context, currentTheme), onAction).also {
                it.captureCandidatePosition = captureCandidatePosition
                it.captureMixedPosition = captureMixedPosition
                it.beginCursorDrag = beginCursorDrag
                addView(it)
            }
            panelId = panel
        }
        if (heightPercent != state.settings.heightPercent) {
            heightPercent = state.settings.heightPercent
            requestLayout()
        }
        view?.render(state)
    }

    fun resetPanel() {
        view?.finishInputView()
        removeAllViews()
        view = null
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val density = resources.displayMetrics.density
        val width = MeasureSpec.getSize(widthMeasureSpec)
        // P0-4: Constant header + body height across idle/composing/voice/panels so keys NEVER jump.
        val body = (KEYBOARD_BODY_DP * heightPercent / 100f)
            .coerceAtMost(resources.configuration.screenHeightDp.coerceAtLeast(240) * .52f)
        val height = resolveSize(((KEYBOARD_HEADER_DP + body) * density).roundToInt(), heightMeasureSpec)
        setMeasuredDimension(width, height)
        val available = KeyboardFrame(0f, 0f, width.toFloat(), height.toFloat())
        val transformed = transformer.transform(available, available)
        val left = transformed.left.coerceIn(0f, available.right)
        val top = transformed.top.coerceIn(0f, available.bottom)
        frame = KeyboardFrame(
            left,
            top,
            transformed.right.coerceIn(left, available.right),
            transformed.bottom.coerceIn(top, available.bottom),
        )
        view?.measure(
            MeasureSpec.makeMeasureSpec((frame.right - frame.left).roundToInt(), MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec((frame.bottom - frame.top).roundToInt(), MeasureSpec.EXACTLY),
        )
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        view?.layout(frame.left.roundToInt(), frame.top.roundToInt(), frame.right.roundToInt(), frame.bottom.roundToInt())
    }
}
