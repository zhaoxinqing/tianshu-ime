package org.zacard.migalaime.app

import android.annotation.TargetApi
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.text.Selection
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.TextAttribute
import android.widget.EditText

/** An editor can advertise this contract only if it validates insertion when handling replaceText. */
internal const val CHECKED_INSERTION = "org.zacard.migalaime.checked_insertion.v1"

internal class CheckedInsertionEditText(context: Context) : EditText(context) {
    private var currentConnection: CheckedConnection? = null

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
        currentConnection = null
        val input = super.onCreateInputConnection(outAttrs) ?: return null
        if (Build.VERSION.SDK_INT < 34 || EditorRoute.from(outAttrs).privateInput) return input
        val extras = outAttrs.extras ?: Bundle().also { outAttrs.extras = it }
        extras.putBoolean(CHECKED_INSERTION, true)
        return CheckedConnection(input, this).also { currentConnection = it }
    }

    @TargetApi(34)
    private class CheckedConnection(input: InputConnection, private val editor: CheckedInsertionEditText) :
        InputConnectionWrapper(input, false) {
        override fun replaceText(start: Int, end: Int, text: CharSequence, newCursorPosition: Int, textAttribute: TextAttribute?): Boolean {
            if (start != end || newCursorPosition != 1 || !beginBatchEdit()) return false
            try {
                val content = editor.text
                fun canInsert(): Boolean = editor.currentConnection === this && editor.hasFocus() &&
                    editor.text === content && start in 0..content.length &&
                    Selection.getSelectionStart(content) == start && Selection.getSelectionEnd(content) == start &&
                    !(start in 1 until content.length && Character.isSurrogatePair(content[start - 1], content[start]))
                if (!canInsert()) return false
                BaseInputConnection.removeComposingSpans(content)
                if (!canInsert()) return false
                content.insert(start, text)
                return true
            } finally {
                endBatchEdit()
            }
        }

        override fun closeConnection() {
            if (editor.currentConnection === this) editor.currentConnection = null
            super.closeConnection()
        }
    }
}
