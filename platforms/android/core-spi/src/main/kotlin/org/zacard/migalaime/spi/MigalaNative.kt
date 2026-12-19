package org.zacard.migalaime.spi

import java.io.Closeable
import java.util.concurrent.atomic.AtomicLong

class MigalaNative private constructor() : Closeable {
    private val handle = AtomicLong(0)

    companion object {
        init { System.loadLibrary("migala_ffi") }

        fun validateScheme(json: String) = validateSchemeNative(json) == 0
        fun rank(request: String): String? = rankNative(request)
        private external fun rankNative(request: String): String?
        fun qwertyHints(mode: ChineseInputMode): String = checkNotNull(qwertyHintsNative(mode.nativeCode))
        fun backupUserDict(path: String): String = checkNotNull(backupUserDictNative(path))
        fun restoreUserDict(path: String, tsv: String) {
            check(restoreUserDictNative(path, tsv) == 0) { "Could not merge user dictionary" }
        }
        fun openReranker(modelDir: String): Long = openRerankerNative(modelDir).also {
            check(it != 0L) { "Could not open neural text reranker" }
        }
        fun destroyReranker(handle: Long) { if (handle != 0L) destroyRerankerNative(handle) }
        fun selfTestReranker(handle: Long) {
            check(selfTestRerankerNative(handle) == 0) { "Neural text reranker self-test failed" }
        }
        fun scoreReranker(handle: Long, context: String, candidatesJson: String): String =
            checkNotNull(scoreRerankerNative(handle, context, candidatesJson))
        fun predictReranker(handle: Long, context: String, seedsJson: String, limit: Int = 10): String =
            checkNotNull(predictRerankerNative(handle, context, seedsJson, limit))

        private external fun validateSchemeNative(json: String): Int
        private external fun qwertyHintsNative(mode: Int): String?
        // ABI placeholder for previous releases. The native stub always returns zero.
private external fun candidateFirstStrokesNative(word: String, slot: Int): Int
private external fun backupUserDictNative(path: String): String?
        private external fun restoreUserDictNative(path: String, tsv: String): Int
        private external fun openRerankerNative(modelDir: String): Long
        private external fun destroyRerankerNative(id: Long)
        private external fun selfTestRerankerNative(id: Long): Int
        private external fun scoreRerankerNative(id: Long, context: String, candidatesJson: String): String?
        private external fun predictRerankerNative(id: Long, context: String, seedsJson: String, limit: Int): String?

        /** Use a private dictionary file and install updates by atomic rename. */
        fun open(dictPath: String, userDictPath: String, schemeJson: String? = null): MigalaNative {
            val engine = MigalaNative()
            val id = engine.openNative(dictPath, userDictPath, schemeJson)
            check(id != 0L) { "Could not open Migala engine" }
            engine.handle.set(id)
            return engine
        }
    }

    fun setMode(mode: Int) = checked(setModeNative(id(), mode))
    fun setFuzzy(flags: Int) = checked(setFuzzyNative(id(), flags))
    fun focusSlot(slot: Int) = checked(focusSlotNative(id(), slot))
    fun setContext(context: String?) = checked(setContextNative(id(), context))
    fun key(codePoint: Int) = checked(keyNative(id(), codePoint))
    fun keyDeferred(codePoint: Int) = checked(keyDeferredNative(id(), codePoint))
    fun pinyin(letter: Char) = checked(pinyinNative(id(), letter.code))
    fun checkpointComposition() = checked(checkpointNative(id()))
    fun settleComposition(keep: Boolean) = checked(settleNative(id(), keep))
    fun backspace() = checked(backspaceNative(id()))
    fun clear() = checked(clearNative(id()))
    fun refreshUserDict() = checked(refreshUserDictNative(id()))
    fun lockSyllable(slot: Int, syllable: String) = checked(lockNative(id(), slot, syllable))
    fun selectCandidate(index: Int) = checked(selectNative(id(), index))
    fun selectCandidateDeferred(index: Int) = checked(selectDeferredNative(id(), index))
    fun learnCommittedPhrase(word: String, pinyin: String) = checked(learnNative(id(), word, pinyin))
    fun mobileSnapshotJson(): String = checkNotNull(mobileSnapshotNative(id()))
    fun predictionExclusionsJson(context: String): String = checkNotNull(predictionExclusionsNative(id(), context))
    fun snapshotJson(): String = checkNotNull(snapshotNative(id()))
    fun predictJson(context: String?, limit: Int = 10): String = checkNotNull(predictNative(id(), context, limit))
    fun suggestEnglishJson(prefix: String, limit: Int = 16): String = checkNotNull(suggestEnglishNative(id(), prefix, limit))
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
    private external fun setModeNative(id: Long, mode: Int): Int
    private external fun setFuzzyNative(id: Long, flags: Int): Int
    private external fun focusSlotNative(id: Long, slot: Int): Int
    private external fun setContextNative(id: Long, context: String?): Int
    private external fun keyNative(id: Long, scalar: Int): Int
    private external fun keyDeferredNative(id: Long, scalar: Int): Int
    private external fun pinyinNative(id: Long, scalar: Int): Int
    private external fun checkpointNative(id: Long): Int
    private external fun settleNative(id: Long, keep: Boolean): Int
    private external fun backspaceNative(id: Long): Int
    private external fun clearNative(id: Long): Int
    private external fun refreshUserDictNative(id: Long): Int
    private external fun lockNative(id: Long, slot: Int, value: String): Int
    private external fun selectNative(id: Long, index: Int): Int
    private external fun selectDeferredNative(id: Long, index: Int): Int
    private external fun learnNative(id: Long, word: String, pinyin: String): Int
    private external fun mobileSnapshotNative(id: Long): String?
    private external fun predictionExclusionsNative(id: Long, context: String): String?
    private external fun snapshotNative(id: Long): String?
    private external fun predictNative(id: Long, context: String?, limit: Int): String?
    private external fun suggestEnglishNative(id: Long, prefix: String, limit: Int): String?
    private external fun pinNative(id: Long, word: String, pinyin: String, value: Boolean): Int
    private external fun blockNative(id: Long, word: String, pinyin: String, value: Boolean): Int
    private external fun exportNative(id: Long): String?
    private external fun importNative(id: Long, value: String): Int
}
