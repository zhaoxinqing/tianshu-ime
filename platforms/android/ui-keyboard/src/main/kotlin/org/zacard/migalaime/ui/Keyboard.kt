package org.zacard.migalaime.ui

import org.zacard.migalaime.spi.KeyboardPanelProvider
class T9Panel : KeyboardPanelProvider { override val panelId = "t9_cn"; override fun render(): Any = this }
