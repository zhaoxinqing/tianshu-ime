package org.zacard.migalaime.app

import org.json.JSONArray
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.ContextualReranker
import org.zacard.migalaime.spi.MigalaNative
import java.io.Closeable
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * Stage-2 asynchronous INT8 neural text reranker session.
 * Runs off the Stage-1 decoder thread with generation-based stale cancellation,
 * lazy mmap loading, 3-minute idle unloading, and OS memory-trim support.
 */
internal class NeuralRerankerSession(
    private val activeModel: () -> TextRerankerModels.Model?,
    private val openNative: (String) -> Long = MigalaNative::openReranker,
    private val scoreNative: (Long, String, String) -> String = MigalaNative::scoreReranker,
    private val destroyNative: (Long) -> Unit = MigalaNative::destroyReranker,
    private val idleMillis: Long = 180_000,
    private val lambda: Float = 1.6f,
) : Closeable, ContextualReranker {

    private val worker = ScheduledThreadPoolExecutor(1) { task -> Thread(task, "Migala neural reranker") }.apply {
        removeOnCancelPolicy = true
    }
    private val latestRequest = AtomicLong(0L)
    @Volatile private var closed = false
    private var handle = 0L // worker only
    private var loadedModelId: String? = null // worker only
    private var idleTask: ScheduledFuture<*>? = null // worker only

    /** Synchronous [ContextualReranker] implementation (used by tests or direct callers). */
    override fun rerank(committedContext: String, candidates: List<Candidate>): List<Candidate> {
        val slice = competingSlice(candidates) ?: return candidates
        val active = activeModel() ?: return candidates
        val scores = scoreOnCurrentThread(active, committedContext, candidates.subList(slice.first, slice.second))
            ?: return candidates
        return applyScores(candidates, slice.first, slice.second, scores)
    }

    /**
     * Schedule an asynchronous Stage-2 rerank for [candidates]. Any newer call supersedes
     * pending work immediately via [latestRequest] without blocking Stage-1 keystrokes.
     */
    fun rerankAsync(
        committedContext: String,
        candidates: List<Candidate>,
        onReranked: (Long, List<Candidate>) -> Unit,
    ): Long? {
        if (closed) return null
        val slice = competingSlice(candidates) ?: return null
        val model = activeModel() ?: return null
        val requestId = latestRequest.incrementAndGet()
        worker.execute {
            if (closed || latestRequest.get() != requestId) return@execute
            try {
                idleTask?.cancel(false)
                idleTask = null
                val nativeHandle = ensureLoaded(model) ?: return@execute
                if (closed || latestRequest.get() != requestId) return@execute
                val sub = candidates.subList(slice.first, slice.second)
                val scores = runScores(nativeHandle, committedContext, sub) ?: return@execute
                if (closed || latestRequest.get() != requestId) return@execute
                val reranked = applyScores(candidates, slice.first, slice.second, scores)
                if (reranked != candidates) {
                    onReranked(requestId, reranked)
                }
            } catch (_: Exception) {
                unload()
            } catch (_: LinkageError) {
                unload()
            } finally {
                scheduleIdleUnload()
            }
        }
        return requestId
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
        private const val MAX_CANDIDATES = 6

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

        internal fun applyScores(
            candidates: List<Candidate>,
            start: Int,
            end: Int,
            neuralScores: FloatArray,
            lambda: Float = 1.6f,
        ): List<Candidate> {
            val slice = candidates.subList(start, end)
            val ranked = slice.indices
                .map { i -> i to (slice[i].score + lambda * neuralScores[i]) }
                .sortedWith(compareByDescending<Pair<Int, Float>> { it.second }.thenBy { it.first })
            val result = ArrayList<Candidate>(candidates.size)
            for (i in 0 until start) result.add(candidates[i])
            for ((srcIdx, combinedScore) in ranked) {
                result.add(slice[srcIdx].copy(score = combinedScore))
            }
            for (i in end until candidates.size) result.add(candidates[i])
            return result
        }
    }
}
