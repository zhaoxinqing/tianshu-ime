package org.zacard.migalaime.spi

import java.io.Closeable
import java.util.concurrent.atomic.AtomicLong

class MigalaNative private constructor() : Closeable {
    private val handle = AtomicLong(0)

    companion object {
        init { System.loadLibrary("migala_ffi") }

        fun validateScheme(json: String) = validateSchemeNative(json) == 0
        fun backupUserDict(path: String): String = checkNotNull(backupUserDictNative(path))
        fun restoreUserDict(path: String, tsv: String) {
            check(restoreUserDictNative(path, tsv) == 0) { "Could not merge user dictionary" }
        }

        private external fun validateSchemeNative(json: String): Int
        private external fun backupUserDictNative(path: String): String?
        private external fun restoreUserDictNative(path: String, tsv: String): Int

        /** Use a private dictionary file and install updates by atomic rename. */
        fun open(dictPath: String, userDictPath: String, schemeJson: String? = null): MigalaNative {
            val engine = MigalaNative()
            val id = engine.openNative(dictPath, userDictPath, schemeJson)
            check(id != 0L) { "Could not open Migala engine" }
            engine.handle.set(id)
            return engine
        }
    }

    fun key(codePoint: Int) = checked(keyNative(id(), codePoint))
    fun keyDeferred(codePoint: Int) = checked(keyDeferredNative(id(), codePoint))
    fun checkpointComposition() = checked(checkpointNative(id()))
    fun settleComposition(keep: Boolean) = checked(settleNative(id(), keep))
    fun backspace() = checked(backspaceNative(id()))
    fun clear() = checked(clearNative(id()))
    fun refreshUserDict() = checked(refreshUserDictNative(id()))
    fun lockSyllable(slot: Int, syllable: String) = checked(lockNative(id(), slot, syllable))
    fun selectCandidate(index: Int) = checked(selectNative(id(), index))
    fun selectCandidateDeferred(index: Int) = checked(selectDeferredNative(id(), index))
    fun learnCommittedPhrase(word: String, pinyin: String) = checked(learnNative(id(), word, pinyin))
    fun snapshotJson(): String = checkNotNull(snapshotNative(id()))
    fun pin(word: String, pinyin: String, pinned: Boolean) = checked(pinNative(id(), word, pinyin, pinned))
    fun block(word: String, pinyin: String, blocked: Boolean) = checked(blockNative(id(), word, pinyin, blocked))
    fun exportTsv(): String = checkNotNull(exportNative(id()))
    fun importTsv(tsv: String) = checked(importNative(id(), tsv))

    override fun close() {
        val id = handle.getAndSet(0)
        if (id != 0L) destroyNative(id)
    }

    private fun id(): Long = handle.get().also { check(it != 0L) { "Migala engine is closed" } }
    private fun checked(code: Int) { check(code == 0) { "Migala native operation failed" } }

    private external fun openNative(dict: String, user: String, scheme: String?): Long
    private external fun destroyNative(id: Long)
    private external fun keyNative(id: Long, scalar: Int): Int
    private external fun keyDeferredNative(id: Long, scalar: Int): Int
    private external fun checkpointNative(id: Long): Int
    private external fun settleNative(id: Long, keep: Boolean): Int
    private external fun backspaceNative(id: Long): Int
    private external fun clearNative(id: Long): Int
    private external fun refreshUserDictNative(id: Long): Int
    private external fun lockNative(id: Long, slot: Int, value: String): Int
    private external fun selectNative(id: Long, index: Int): Int
    private external fun selectDeferredNative(id: Long, index: Int): Int
    private external fun learnNative(id: Long, word: String, pinyin: String): Int
    private external fun snapshotNative(id: Long): String?
    private external fun pinNative(id: Long, word: String, pinyin: String, value: Boolean): Int
    private external fun blockNative(id: Long, word: String, pinyin: String, value: Boolean): Int
    private external fun exportNative(id: Long): String?
    private external fun importNative(id: Long, value: String): Int
}
