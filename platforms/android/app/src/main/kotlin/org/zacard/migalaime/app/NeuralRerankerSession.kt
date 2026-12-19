package org.zacard.migalaime.app

import org.json.JSONArray
import org.json.JSONObject
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.ContextualReranker
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.PinyinChoice
import java.io.Closeable
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeoutException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Stage-2 INT8 neural text reranker session with Nova-inspired 10 ms synchronous
 * anti-flicker window + async fallback, Migala3 heterophone collision entropy scaling,
 * personal user-word loyalty shield, and left-bar pinyin AI sorting.
 */
internal class NeuralRerankerSession(
    private val activeModel: () -> TextRerankerModels.Model?,
    private val openNative: (String) -> Long = MigalaNative::openReranker,
    private val scoreNative: (Long, String, String) -> String = MigalaNative::scoreReranker,
    private val predictNative: (Long, String, String, Int) -> String = MigalaNative::predictReranker,
    private val destroyNative: (Long) -> Unit = MigalaNative::destroyReranker,
    private val idleMillis: Long = 180_000,
    private val lambda: Float = 1.6f,
) : Closeable, ContextualReranker {

    data class LiveStats(
        val totalRuns: Int,
        val totalPromotions: Int,
        val lastLatencyMs: Float,
        val lastTopCandidate: String,
        val lastPromoted: Boolean,
    )

    data class DiagnosticResult(
        val latencyMs: Float,
        val hospitalWinner: String,
        val hospitalMargin: Float,
        val meetingWinner: String,
        val meetingMargin: Float,
        val passed: Boolean,
    )

    data class RerankOutcome(
        val candidates: List<Candidate>,
        val pinyinChoices: List<PinyinChoice>,
        val promoted: Boolean,
    )

    data class PredictionOutcome(
        val predictions: List<String>,
        val promoted: Boolean,
    )

    private val worker = ScheduledThreadPoolExecutor(1) { task -> Thread(task, "Migala neural reranker") }.apply {
        removeOnCancelPolicy = true
    }
    private val latestRequest = AtomicLong(0L)
    @Volatile private var closed = false
    private var handle = 0L // worker only
    private var loadedModelId: String? = null // worker only
    private var idleTask: ScheduledFuture<*>? = null // worker only

    // Model changes are announced by TextRerankerOperations. Cache absence too.
    @Volatile private var cachedModel = activeModel()
    private val outstanding = AtomicInteger()

    fun isModelReady(): Boolean = cachedModel != null

    /** Synchronous [ContextualReranker] implementation (used by tests or direct callers). */
    override fun rerank(committedContext: String, candidates: List<Candidate>): List<Candidate> {
        val slice = competingSlice(candidates) ?: return candidates
        val active = cachedModel ?: return candidates
        val scores = scoreOnCurrentThread(active, committedContext, candidates.subList(slice.first, slice.second))
            ?: return candidates
        return applyScores(candidates, (slice.first until slice.second).toList(), scores, lambda, committedContext)
    }

    // A running native call cannot be interrupted. Never spend a later key's
    // synchronous budget waiting behind it. Only the newest queued job may run.
    private fun <T : Any> infer(
        model: TextRerankerModels.Model,
        budgetMs: Long,
        onLate: (Long, T) -> Unit,
        compute: (Long) -> T?,
    ): T? {
        val request = latestRequest.incrementAndGet()
        val result = CompletableFuture<T?>()
        val busy = outstanding.getAndIncrement() != 0
        fun current() = !closed && latestRequest.get() == request && cachedModel === model
        worker.execute {
            var outcome: T? = null
            try {
                if (!current()) return@execute
                idleTask?.cancel(false)
                idleTask = null
                val native = ensureLoaded(model) ?: return@execute
                if (current()) outcome = compute(native)
            } catch (error: Exception) {
                LocalEventLog.record(LocalEventLog.Event.Rerank, error)
                unload()
            } catch (error: LinkageError) {
                LocalEventLog.record(LocalEventLog.Event.Rerank, error)
                unload()
            } finally {
                outstanding.decrementAndGet()
                result.complete(if (current()) outcome else null)
                scheduleIdleUnload()
            }
        }
        if (!busy && budgetMs > 0) {
            try {
                return result.get(budgetMs, TimeUnit.MILLISECONDS)
            } catch (_: TimeoutException) {
                // thenAccept also handles completion between timeout and registration.
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        result.thenAccept { if (it != null && current()) onLate(request, it) }
        return null
    }

    fun rerankWithSyncWindow(
        committedContext: String,
        composition: Composition,
        syncBudgetMs: Long = 10L,
        onAsyncLate: (Long, RerankOutcome) -> Unit,
    ): RerankOutcome? {
        if (closed) return null
        val candidates = composition.candidates
        val slots = composition.rankingSlots ?: competingSlice(candidates)?.let { (it.first until it.second).toList() } ?: return null
        if (slots.size < 2 || slots.any { it !in candidates.indices || candidates[it].pinned }) return null
        val model = cachedModel ?: return null
        return infer(model, syncBudgetMs, onAsyncLate) { native ->
            val sub = slots.map(candidates::get)
            val start = System.nanoTime()
            val scores = runScores(native, committedContext, sub) ?: return@infer null
            val elapsedMs = (System.nanoTime() - start) / 1_000_000f
            val reranked = applyScores(candidates, slots, scores, lambda, committedContext)
            val promoted = reranked.firstOrNull()?.text != candidates.firstOrNull()?.text
            val reorderedPinyin = reorderPinyinChoices(composition, reranked)
            recordStats(elapsedMs, reranked.firstOrNull()?.text.orEmpty(), promoted)
            if (reranked != candidates || reorderedPinyin != composition.pinyinChoices || promoted) {
                RerankOutcome(reranked, reorderedPinyin, promoted)
            } else null
        }
    }

    /**
     * AI-enhanced post-commit next-word prediction inside a 10 ms synchronous anti-flicker window
     * (falls back to [onAsyncLate] if inference exceeds [syncBudgetMs]).
     */
    fun predictWithSyncWindow(
        committedContext: String,
        seeds: List<String>,
        limit: Int = 10,
        syncBudgetMs: Long = 10L,
        excluded: Set<String> = emptySet(),
        onAsyncLate: (Long, PredictionOutcome) -> Unit,
    ): PredictionOutcome? {
        if (closed || committedContext.isEmpty() || seeds.isEmpty()) return null
        val model = cachedModel ?: return null
        return infer(model, syncBudgetMs, onAsyncLate) { native ->
            val payload = JSONArray().apply { seeds.forEach { put(it) } }.toString()
            val start = System.nanoTime()
            val raw = predictNative(native, committedContext, payload, limit)
            val elapsedMs = (System.nanoTime() - start) / 1_000_000f
            val parsed = JSONObject(raw)
            val arr = parsed.getJSONArray("predictions")
            val preds = List(arr.length()) { arr.getString(it) }.filterNot { it in excluded }
            val promoted = parsed.optBoolean("promoted", false) && preds.firstOrNull() != seeds.first()
            recordStats(elapsedMs, preds.firstOrNull().orEmpty(), promoted)
            if (preds.isNotEmpty() && (preds != seeds || promoted)) PredictionOutcome(preds, promoted) else null
        }
    }

    /** Async-only convenience wrapper. */
    fun rerankAsync(
        committedContext: String,
        candidates: List<Candidate>,
        onReranked: (Long, List<Candidate>, Boolean) -> Unit,
    ): Long? {
        if (closed) return null
        val comp = Composition(preedit = "_", candidates = candidates)
        val before = latestRequest.get()
        val sync = rerankWithSyncWindow(committedContext, comp, syncBudgetMs = 0L) { reqId, outcome ->
            onReranked(reqId, outcome.candidates, outcome.promoted)
        }
        val after = latestRequest.get()
        if (after == before) return null
        if (sync != null) onReranked(after, sync.candidates, sync.promoted)
        return after
    }

    fun cancelPending() {
        latestRequest.incrementAndGet()
    }

    fun reloadModel() {
        if (closed) return
        cachedModel = activeModel()
        latestRequest.incrementAndGet()
        worker.execute(::unload)
    }

    fun trimMemory() {
        if (closed) return
        worker.execute(::unload)
    }

    override fun close() {
        if (closed) return
        closed = true
        latestRequest.incrementAndGet()
        worker.execute(::unload)
        worker.shutdown()
    }

    private fun scoreOnCurrentThread(
        model: TextRerankerModels.Model,
        context: String,
        slice: List<Candidate>,
    ): FloatArray? {
        val h = runCatching { openNative(model.directory.absolutePath) }.getOrNull() ?: return null
        return try {
            runScores(h, context, slice)
        } finally {
            runCatching { destroyNative(h) }
        }
    }

    private fun ensureLoaded(model: TextRerankerModels.Model): Long? {
        if (handle != 0L && loadedModelId == model.id) return handle
        unload()
        val opened = openNative(model.directory.absolutePath)
        if (opened == 0L) return null
        handle = opened
        loadedModelId = model.id
        return handle
    }

    private fun runScores(nativeHandle: Long, context: String, slice: List<Candidate>): FloatArray? {
        val json = JSONArray().apply { slice.forEach { put(it.text) } }.toString()
        val raw = scoreNative(nativeHandle, context, json)
        val parsed = JSONArray(raw)
        if (parsed.length() != slice.size) return null
        return FloatArray(parsed.length()) { index -> parsed.getDouble(index).toFloat() }
    }

    private fun scheduleIdleUnload() {
        if (closed || handle == 0L) return
        idleTask?.cancel(false)
        val token = latestRequest.get()
        idleTask = worker.schedule({
            if (!closed && latestRequest.get() == token) unload()
        }, idleMillis, TimeUnit.MILLISECONDS)
    }

    private fun unload() {
        idleTask?.cancel(false)
        idleTask = null
        val old = handle
        handle = 0L
        loadedModelId = null
        if (old != 0L) runCatching { destroyNative(old) }
    }

    companion object {
        private val runCounter = AtomicInteger(0)
        private val promotionCounter = AtomicInteger(0)
        @Volatile var liveStats: LiveStats? = null
            private set

        private fun recordStats(latencyMs: Float, topCandidate: String, promoted: Boolean) {
            val runs = runCounter.incrementAndGet()
            val promos = if (promoted) promotionCounter.incrementAndGet() else promotionCounter.get()
            liveStats = LiveStats(runs, promos, latencyMs, topCandidate, promoted)
        }

        /** Re-rank unlocked left-bar `pinyinChoices` so the AI-winning syllable floats to the top! */
        internal fun reorderPinyinChoices(composition: Composition, reranked: List<Candidate>): List<PinyinChoice> {
            val choices = composition.pinyinChoices
            if (choices.size < 2) return choices
            val slot = choices.first().slot
            // Never reorder if the user already explicitly locked this slot!
            if (composition.locks.containsKey(slot)) return choices
            val preferredSyllables = LinkedHashSet<String>()
            for (cand in reranked.take(4)) {
                val syls = cand.pinyin.split(' ')
                val match = if (slot < syls.size) syls[slot] else syls.firstOrNull()
                if (!match.isNullOrEmpty()) preferredSyllables.add(match)
            }
            if (preferredSyllables.isEmpty()) return choices
            val prioritized = ArrayList<PinyinChoice>(choices.size)
            for (pref in preferredSyllables) {
                choices.firstOrNull { it.spelling == pref }?.let { prioritized.add(it) }
            }
            for (item in choices) {
                if (item !in prioritized) prioritized.add(item)
            }
            return prioritized
        }

        /** Run an on-demand diagnostic inference pass against [model] for user-visible verification. */
        fun runDiagnostic(
            model: TextRerankerModels.Model,
            openNative: (String) -> Long = MigalaNative::openReranker,
            scoreNative: (Long, String, String) -> String = MigalaNative::scoreReranker,
            destroyNative: (Long) -> Unit = MigalaNative::destroyReranker,
        ): DiagnosticResult {
            val h = openNative(model.directory.absolutePath)
            try {
                scoreNative(h, "今天去医院", """["挂好","挂号"]""")
                val t0 = System.nanoTime()
                val hospArr = JSONArray(scoreNative(h, "今天去医院", """["挂好","挂号","刮豪","寡好","褂号","呱号"]"""))
                val elapsedMs = (System.nanoTime() - t0) / 1_000_000f
                val guaHaoBad = hospArr.getDouble(0).toFloat()
                val guaHaoGood = hospArr.getDouble(1).toFloat()
                val hospMargin = guaHaoGood - guaHaoBad
                val hospWinner = if (guaHaoGood >= guaHaoBad) "挂号" else "挂好"

                val meetArr = JSONArray(scoreNative(h, "参加下午的", """["回忆","会议"]"""))
                val huiYiBad = meetArr.getDouble(0).toFloat()
                val huiYiGood = meetArr.getDouble(1).toFloat()
                val meetMargin = huiYiGood - huiYiBad
                val meetWinner = if (huiYiGood >= huiYiBad) "会议" else "回忆"
                return DiagnosticResult(
                    latencyMs = elapsedMs,
                    hospitalWinner = hospWinner,
                    hospitalMargin = hospMargin,
                    meetingWinner = meetWinner,
                    meetingMargin = meetMargin,
                    passed = hospWinner == "挂号" && meetWinner == "会议",
                )
            } finally {
                runCatching { destroyNative(h) }
            }
        }

        internal fun competingSlice(candidates: List<Candidate>): Pair<Int, Int>? {
            if (candidates.size < 2) return null
            val spans = JSONArray()
            candidates.forEach { spans.put(if (it.pinned) -1 else it.consumedSyllables) }
            val raw = MigalaNative.rank(JSONObject().put("spans", spans).toString()) ?: return null
            if (raw == "null") return null
            val bounds = JSONArray(raw)
            return bounds.getInt(0) to bounds.getInt(1)
        }

        internal fun applyScores(
            candidates: List<Candidate>,
            slots: List<Int>,
            neuralScores: FloatArray,
            lambda: Float = 1.6f,
            context: String = "",
        ): List<Candidate> {
            if (neuralScores.size != slots.size || neuralScores.any { !it.isFinite() }) return candidates
            val rows = JSONArray()
            slots.forEachIndexed { index, slot ->
                val candidate = candidates[slot]
                if (!candidate.score.isFinite()) return candidates
                rows.put(JSONArray().put(candidate.text).put(candidate.pinyin).put(candidate.score.toDouble())
                    .put(candidate.userBoosted).put(neuralScores[index].toDouble()))
            }
            val request = JSONObject().put("contextual", JSONArray().put(lambda.toDouble()).put(rows).put(context))
            val ranked = JSONArray(MigalaNative.rank(request.toString()) ?: return candidates)
            if (ranked.length() != slots.size) return candidates
            val result = candidates.toMutableList()
            for (index in 0 until ranked.length()) {
                val pair = ranked.getJSONArray(index)
                result[slots[index]] = candidates[slots[pair.getInt(0)]].copy(score = pair.getDouble(1).toFloat())
            }
            return result
        }
    }
}
