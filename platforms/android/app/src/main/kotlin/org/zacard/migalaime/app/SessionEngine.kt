package org.zacard.migalaime.app

import android.content.Context
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.PinyinChoice
import org.zacard.migalaime.spi.SchemeKeyHints
import java.io.Closeable
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

internal data class EngineSnapshot(
    val composition: Composition = Composition(),
    val committed: String? = null,
    val action: String = "NoOp",
    val learning: ConfirmedPhrase? = null,
)

internal data class ConfirmedPhrase(val text: String, val reading: String)

internal interface SessionEngine : Closeable {
    val schemeHints: SchemeKeyHints? get() = null
    fun setMode(mode: ChineseInputMode) = Unit
    fun setFuzzy(flags: Int) = Unit
    fun focusSlot(slot: Int) = Unit
    fun setContext(context: String?) = Unit
    fun pinyin(letter: Char) = Unit
    fun key(digit: Int)
    fun checkpoint()
    fun settle(keep: Boolean)
    fun backspace()
    fun clear()
    fun refreshDictionary() = Unit
    fun lock(choice: PinyinChoice)
    fun select(index: Int)
    fun learn(phrase: ConfirmedPhrase)
    fun pin(candidate: Candidate)
    fun block(candidate: Candidate)
    fun snapshot(): EngineSnapshot
    fun predictionExclusions(context: String): Set<String> = emptySet()
    fun predictNext(context: String?, limit: Int = 10): List<String> = emptyList()
    fun suggestEnglish(prefix: String, limit: Int = 16): List<Candidate> = emptyList()
}

internal class NativeSessionEngine(
    private val native: MigalaNative,
    override val schemeHints: SchemeKeyHints? = null,
) : SessionEngine {
    override fun setMode(mode: ChineseInputMode) = native.setMode(mode.nativeCode)
    override fun setFuzzy(flags: Int) = native.setFuzzy(flags)
    override fun focusSlot(slot: Int) = native.focusSlot(slot)
    override fun setContext(context: String?) = native.setContext(context)
    override fun pinyin(letter: Char) = native.pinyin(letter)
    override fun key(digit: Int) = native.keyDeferred('0'.code + digit)
    override fun checkpoint() = native.checkpointComposition()
    override fun settle(keep: Boolean) = native.settleComposition(keep)
    override fun backspace() = native.backspace()
    override fun clear() = native.clear()
    override fun refreshDictionary() = native.refreshUserDict()
    override fun lock(choice: PinyinChoice) = native.lockSyllable(choice.slot, choice.spelling)
    override fun select(index: Int) = native.selectCandidateDeferred(index)
    override fun learn(phrase: ConfirmedPhrase) = native.learnCommittedPhrase(phrase.text, phrase.reading)
    override fun pin(candidate: Candidate) = native.pin(candidate.text, candidate.pinyin, !candidate.pinned)
    override fun block(candidate: Candidate) = native.block(candidate.text, candidate.pinyin, true)
    override fun snapshot() = parseSnapshot(native.mobileSnapshotJson())
    override fun predictionExclusions(context: String): Set<String> {
        val items = JSONArray(native.predictionExclusionsJson(context))
        return buildSet { for (i in 0 until items.length()) add(items.getString(i)) }
    }
    override fun predictNext(context: String?, limit: Int): List<String> = runCatching {
        val arr = JSONArray(native.predictJson(context, limit))
        List(arr.length()) { arr.getString(it) }
    }.getOrDefault(emptyList())
    override fun suggestEnglish(prefix: String, limit: Int): List<Candidate> = runCatching {
        parseCandidates(JSONArray(native.suggestEnglishJson(prefix, limit)))
    }.getOrDefault(emptyList())
    override fun close() = native.close()

    companion object {
        fun open(context: Context): SessionEngine {
            val dictionary = ensureExtractedDictionary(context)
            val scheme = LocalAssetStore(context).scheme()
            val user = context.filesDir.resolve(LocalAssetStore.UserDictionaryFile)
            return NativeSessionEngine(MigalaNative.open(dictionary.absolutePath, user.absolutePath, scheme.json), scheme.hints)
        }

        private fun ensureExtractedDictionary(context: Context): File {
            val dictionary = context.filesDir.resolve("sys_dict.bin")
            val stampFile = context.filesDir.resolve("sys_dict.bin.stamp")
            val expectedStamp = dictionaryStamp(context)
            if (expectedStamp != null && dictionary.isFile && dictionary.length() > 0 &&
                runCatching { stampFile.readText(Charsets.UTF_8) }.getOrNull() == expectedStamp) {
                return dictionary
            }
            val staged = File.createTempFile("dictionary-", ".tmp", context.filesDir)
            try {
                context.assets.open("sys_dict.bin").use { input ->
                    staged.outputStream().use { output ->
                        input.copyTo(output)
                        output.fd.sync()
                    }
                }
                Files.move(staged.toPath(), dictionary.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                if (expectedStamp != null) {
                    runCatching { stampFile.writeText(expectedStamp, Charsets.UTF_8) }
                }
            } finally {
                staged.delete()
            }
            return dictionary
        }

        private fun dictionaryStamp(context: Context): String? = runCatching {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            val version = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else @Suppress("DEPRECATION") info.versionCode.toLong()
            val length = context.assets.openFd("sys_dict.bin").use { it.length }
            "$version:${info.lastUpdateTime}:$length"
        }.getOrNull()

        internal fun parseSnapshot(json: String): EngineSnapshot {
            val snapshot = JSONObject(json)
            val digits = snapshot.getJSONArray("digits")
            val locks = snapshot.getJSONArray("locks")
            val candidates = snapshot.getJSONArray("candidates")
            val pinyin = snapshot.getJSONArray("pinyin_candidates")
            return EngineSnapshot(
                Composition(
                    preedit = snapshot.getString("preedit"),
                    digits = List(digits.length()) { digits.getInt(it) },
                    locks = buildMap {
                        for (index in 0 until locks.length()) {
                            val lock = locks.getJSONArray(index)
                            put(lock.getInt(0), lock.getString(1))
                        }
                    },
                    candidates = unpackCandidates(candidates, snapshot.optJSONObject("characters")),
                    rankingSlots = snapshot.optJSONArray("ranking_slots")?.let { slots ->
                        List(slots.length()) { slots.getInt(it) }
                    },
                    pinyinChoices = List(pinyin.length()) {
                        val item = pinyin.getJSONObject(it)
                        PinyinChoice(item.getInt("slot"), item.getString("spelling"))
                    },
                    syllableCount = snapshot.optInt("syllable_count", (digits.length() + 1) / 2),
                    focusSlot = if (snapshot.has("focus_slot") && !snapshot.isNull("focus_slot")) {
                        snapshot.getInt("focus_slot")
                    } else null,
                ),
                committed = if (snapshot.isNull("committed_text")) null else snapshot.getString("committed_text"),
                action = snapshot.getString("action"),
                learning = if (snapshot.isNull("deferred_reading")) null
                else ConfirmedPhrase(snapshot.getString("completed_phrase"), snapshot.getString("deferred_reading")),
            )
        }

        private fun unpackCandidates(candidates: JSONArray, columns: JSONObject?): List<Candidate> {
            val other = parseCandidates(candidates)
            if (columns == null) return other
            val indices = columns.getJSONArray("indices")
            val text = columns.getString("text")
            val pinyin = columns.getJSONArray("pinyin")
            val scores = columns.getJSONArray("scores")
            val units = columns.getJSONArray("units")
            var offset = 0
            var row = 0
            return List(other.size + indices.length()) { index ->
                if (row < indices.length() && indices.getInt(row) == index) {
                    val end = offset + Character.charCount(text.codePointAt(offset))
                    val value = Candidate(text.substring(offset, end), pinyin.getString(row),
                        CandidateKind.Character, 1, score = scores.getDouble(row).toFloat(),
                        consumedUnits = units.getInt(row))
                    offset = end
                    row++
                    value
                } else other[index - row]
            }
        }

        internal fun parseCandidates(candidates: JSONArray): List<Candidate> = List(candidates.length()) {
            val item = candidates.getJSONObject(it)
            Candidate(
                item.getString("text"),
                item.getString("pinyin"),
                CandidateKind.valueOf(item.getString("kind")),
                item.getInt("consumed_syllables"),
                item.getBoolean("pinned"),
                item.optDouble("score", 0.0).toFloat(),
                item.optBoolean("corrected", false),
                item.optBoolean("user_boosted", false),
                item.optInt("consumed_units", -1).takeIf { it >= 0 },
            )
        }
    }
}
