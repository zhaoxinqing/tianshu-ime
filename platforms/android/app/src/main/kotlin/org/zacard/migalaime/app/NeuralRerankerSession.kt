package org.zacard.migalaime.app

import org.json.JSONArray
import org.json.JSONObject
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.ContextualReranker
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.PinyinChoice
import java.io.Closeable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.pow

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
    private val experiment: () -> Experiment? = { null },
    private val onEvaluated: ((indices: List<Int>, scores: FloatArray) -> Unit)? = null,
) : Closeable, ContextualReranker {

    data class Experiment(val minPromotionMargin: Float = 0f, val protectedStatisticalLead: Float = Float.POSITIVE_INFINITY)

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

    fun isModelReady(): Boolean = activeModel() != null

    /** Synchronous [ContextualReranker] implementation (used by tests or direct callers). */
    override fun rerank(committedContext: String, candidates: List<Candidate>): List<Candidate> {
        val policy = experiment()
        val indices = competingIndices(Composition(candidates = candidates), policy)
        if (indices.size < 2) return candidates
        val active = activeModel() ?: return candidates
        val scores = scoreOnCurrentThread(active, committedContext, indices.map(candidates::get))
            ?: return candidates
        onEvaluated?.invoke(indices, scores.copyOf())
        return applyScores(candidates, indices, scores, lambda, policy)
    }

    /**
     * Nova-inspired short synchronous window (`syncBudgetMs`, default 10 ms) + async fallback:
     * If inference finishes within [syncBudgetMs] (typical cached-context latency is ~6.4 ms),
     * returns the reranked result immediately so Stage 1 renders the final order with ZERO
     * candidate-bar flash! Otherwise returns `null` immediately at [syncBudgetMs] and invokes
     * [onAsyncLate] when ready.
     */
    fun rerankWithSyncWindow(
        committedContext: String,
        composition: Composition,
        syncBudgetMs: Long = 10L,
        onAsyncLate: (Long, RerankOutcome) -> Unit,
    ): RerankOutcome? {
        if (closed) return null
        val candidates = composition.candidates
        val policy = experiment()
        val indices = competingIndices(composition, policy)
        if (indices.size < 2) return null
        val model = activeModel() ?: return null
        val requestId = latestRequest.incrementAndGet()
        val syncLatch = CountDownLatch(1)
        val syncResult = AtomicReference<RerankOutcome?>(null)
        val syncTimedOut = AtomicReference(false)

        worker.execute {
            if (closed || latestRequest.get() != requestId) {
                syncLatch.countDown()
                return@execute
            }
            try {
                idleTask?.cancel(false)
                idleTask = null
                val nativeHandle = ensureLoaded(model)
                if (nativeHandle == null || closed || latestRequest.get() != requestId) {
                    syncLatch.countDown()
                    return@execute
                }
                val sub = indices.map(candidates::get)
                val t0 = System.nanoTime()
                val scores = runScores(nativeHandle, committedContext, sub)
                val elapsedMs = (System.nanoTime() - t0) / 1_000_000f
                if (scores == null || closed || latestRequest.get() != requestId) {
                    syncLatch.countDown()
                    return@execute
                }
                onEvaluated?.invoke(indices, scores.copyOf())
                val reranked = applyScores(candidates, indices, scores, lambda, policy)
                val promoted = reranked.firstOrNull()?.text != candidates.firstOrNull()?.text
                val reorderedPinyin = reorderPinyinChoices(composition, reranked)
                recordStats(elapsedMs, reranked.firstOrNull()?.text.orEmpty(), promoted)
                if (reranked != candidates || reorderedPinyin != composition.pinyinChoices || promoted) {
                    val outcome = RerankOutcome(reranked, reorderedPinyin, promoted)
                    syncResult.set(outcome)
                    syncLatch.countDown()
                    if (syncTimedOut.get() && !closed && latestRequest.get() == requestId) {
                        onAsyncLate(requestId, outcome)
                    }
                } else {
                    syncLatch.countDown()
                }
            } catch (_: Exception) {
                unload()
                syncLatch.countDown()
            } catch (_: LinkageError) {
                unload()
                syncLatch.countDown()
            } finally {
                scheduleIdleUnload()
            }
        }

        if (syncBudgetMs > 0L) {
            val finishedInWindow = runCatching { syncLatch.await(syncBudgetMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (finishedInWindow) {
                return syncResult.get()
            }
        }
        syncTimedOut.set(true)
        // Double-check in case worker completed right as timeout flipped
        val raced = syncResult.getAndSet(null)
        if (raced != null) {
            return raced
        }
        return null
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
        onAsyncLate: (Long, PredictionOutcome) -> Unit,
    ): PredictionOutcome? {
        if (closed || committedContext.isEmpty() || seeds.isEmpty()) return null
        val model = activeModel() ?: return null
        val requestId = latestRequest.incrementAndGet()
        val syncLatch = CountDownLatch(1)
        val syncResult = AtomicReference<PredictionOutcome?>(null)
        val syncTimedOut = AtomicReference(false)

        worker.execute {
            if (closed || latestRequest.get() != requestId) {
                syncLatch.countDown()
                return@execute
            }
            try {
                idleTask?.cancel(false)
                idleTask = null
                val nativeHandle = ensureLoaded(model)
                if (nativeHandle == null || closed || latestRequest.get() != requestId) {
                    syncLatch.countDown()
                    return@execute
                }
                val payload = JSONArray().apply { seeds.forEach { put(it) } }.toString()
                val t0 = System.nanoTime()
                val raw = predictNative(nativeHandle, committedContext, payload, limit)
                val elapsedMs = (System.nanoTime() - t0) / 1_000_000f
                if (closed || latestRequest.get() != requestId) {
                    syncLatch.countDown()
                    return@execute
                }
                val parsed = JSONObject(raw)
                val arr = parsed.getJSONArray("predictions")
                val preds = List(arr.length()) { arr.getString(it) }
                val promoted = parsed.optBoolean("promoted", false)
                recordStats(elapsedMs, preds.firstOrNull().orEmpty(), promoted)
                if (preds.isNotEmpty() && (preds != seeds || promoted)) {
                    val outcome = PredictionOutcome(preds, promoted)
                    syncResult.set(outcome)
                    syncLatch.countDown()
                    if (syncTimedOut.get() && !closed && latestRequest.get() == requestId) {
                        onAsyncLate(requestId, outcome)
                    }
                } else {
                    syncLatch.countDown()
                }
            } catch (_: Exception) {
                unload()
                syncLatch.countDown()
            } catch (_: LinkageError) {
                unload()
                syncLatch.countDown()
            } finally {
                scheduleIdleUnload()
            }
        }

        if (syncBudgetMs > 0L) {
            val finishedInWindow = runCatching { syncLatch.await(syncBudgetMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (finishedInWindow) {
                return syncResult.get()
            }
        }
        syncTimedOut.set(true)
        val raced = syncResult.getAndSet(null)
        if (raced != null) {
            return raced
        }
        return null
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
        private const val MAX_CANDIDATES = 8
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
            val start = candidates.indexOfFirst { !it.pinned }
            if (start < 0 || start + 1 >= candidates.size) return null
            val span = candidates[start].consumedSyllables
            var end = start
            while (end < candidates.size && end - start < MAX_CANDIDATES &&
                !candidates[end].pinned && candidates[end].consumedSyllables == span) {
                end++
            }
            return if (end - start >= 2) start to end else null
        }

        internal fun competingIndices(composition: Composition, policy: Experiment?): List<Int> {
            val candidates = composition.candidates
            if (policy == null) {
                val slice = competingSlice(candidates) ?: return emptyList()
                return (slice.first until slice.second).toList()
            }
            if (composition.hasExplicitSyllableEdit || composition.locks.isNotEmpty()) return emptyList()
            val first = candidates.firstOrNull { !it.pinned } ?: return emptyList()
            if (first.consumedUnits <= 0 || first.kind == CandidateKind.Prefix ||
                first.kind == CandidateKind.Extension || first.pinyin.isEmpty() || first.pinyin == "@en") return emptyList()
            val singleCharacter = first.kind == CandidateKind.Character
            return candidates.indices.asSequence().filter { index ->
                val candidate = candidates[index]
                !candidate.pinned && candidate.consumedUnits == first.consumedUnits &&
                    (candidate.kind == CandidateKind.Character) == singleCharacter &&
                    candidate.kind != CandidateKind.Prefix && candidate.kind != CandidateKind.Extension &&
                    candidate.pinyin.isNotEmpty() && candidate.pinyin != "@en"
            }.take(MAX_CANDIDATES).toList().takeIf { it.size >= 2 }.orEmpty()
        }

        internal fun applyScores(
            candidates: List<Candidate>,
            start: Int,
            end: Int,
            neuralScores: FloatArray,
            lambda: Float = 1.6f,
        ): List<Candidate> = applyScores(candidates, (start until end).toList(), neuralScores, lambda, null)

        internal fun applyScores(
            candidates: List<Candidate>,
            indices: List<Int>,
            neuralScores: FloatArray,
            lambda: Float = 1.6f,
            policy: Experiment? = null,
        ): List<Candidate> {
            val slice = indices.map(candidates::get)
            val distinctPinyins = slice.map { it.pinyin }.filter { it.isNotEmpty() }.toSet().size
            val entropyBoost = when {
                distinctPinyins >= 3 -> 1.25f
                distinctPinyins == 2 -> 1.10f
                else -> 1.0f
            }
            val ranked = slice.indices
                .map { i ->
                    val charLen = slice[i].text.length.coerceIn(1, 6).toDouble()
                    val effectiveLambda = lambda * entropyBoost * charLen.pow(0.65).toFloat()
                    val loyaltyShield = if (slice[i].userBoosted) 1.4f else 0f
                    i to (slice[i].score + loyaltyShield + effectiveLambda * neuralScores[i])
                }
                .sortedWith(compareByDescending<Pair<Int, Float>> { it.second }.thenBy { it.first })
            val winner = ranked.first()
            val incumbent = ranked.first { it.first == 0 }
            val order = if (policy != null && winner.first != 0 &&
                (winner.second - incumbent.second < policy.minPromotionMargin ||
                    slice[0].score - slice[winner.first].score >= policy.protectedStatisticalLead)) {
                listOf(incumbent) + ranked.filter { it.first != 0 }
            } else ranked
            val result = candidates.toMutableList()
            for ((slot, rankedCandidate) in order.withIndex()) {
                val (source, score) = rankedCandidate
                result[indices[slot]] = slice[source].copy(score = score)
            }
            return result
        }
    }
}
