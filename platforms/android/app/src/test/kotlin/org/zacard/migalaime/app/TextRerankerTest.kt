package org.zacard.migalaime.app

import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.Candidate
import org.zacard.migalaime.spi.CandidateKind
import org.zacard.migalaime.spi.ChineseInputMode
import org.zacard.migalaime.spi.Composition
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardSettings
import org.zacard.migalaime.spi.KeyboardUiState
import org.zacard.migalaime.spi.MigalaNative
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TextRerankerTest {
    @get:Rule val temporary = TemporaryFolder()

    private fun validManifestJson(modelId: String = "test-zh-int8", name: String = "测试重排模型"): ByteArray =
        """{"version":1,"modelId":"$modelId","name":"$name","architecture":"gpt2-causal-int8","quantization":"int8"}"""
            .encodeToByteArray()

    private fun makeZip(entries: List<Pair<String, ByteArray>>): ByteArray = ByteArrayOutputStream().also { out ->
        ZipOutputStream(out).use { zip ->
            for ((name, bytes) in entries) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(bytes)
                zip.closeEntry()
            }
        }
    }.toByteArray()

    private fun validZip(prefix: String = "", modelId: String = "test-zh-int8"): ByteArray = makeZip(
        listOf(
            "${prefix}manifest.json" to validManifestJson(modelId = modelId),
            "${prefix}vocab.txt" to "[CLS]\n[UNK]\n挂\n号\n".encodeToByteArray(),
            "${prefix}model.int8.mglm" to byteArrayOf(1, 2, 3, 4),
        ),
    )

    @Test fun importValidFlatAndNestedArchivesRejectsUnsafeAndCleansUp() {
        val root = temporary.newFolder()
        val store = TextRerankerModels(root)
        assertNull(store.active())

        // 1. Flat archive succeeds
        val first = store.importArchive(validZip(modelId = "m1").inputStream()) {}
        assertEquals("m1", first.modelId)
        assertEquals(first, store.active())

        // 2. Single top-level folder + __MACOSX/.DS_Store succeeds and retires replaced model
        val nestedBytes = makeZip(
            listOf(
                "__MACOSX/._manifest.json" to byteArrayOf(0),
                "bundle/.DS_Store" to byteArrayOf(0),
                "bundle/manifest.json" to validManifestJson(modelId = "m2", name = "嵌套模型"),
                "bundle/vocab.txt" to "[CLS]\n[UNK]\n".encodeToByteArray(),
                "bundle/model.int8.mglm" to byteArrayOf(9, 8, 7),
            ),
        )
        val second = store.importArchive(nestedBytes.inputStream()) {}
        assertEquals("m2", second.modelId)
        assertEquals("嵌套模型", second.name)
        assertEquals(second, store.active())
        assertEquals(listOf(second), store.available())

        // 2b. V2 Qwen3-distilled Q4_0 archive (`model.q4.mglm`, `version: 2`, `q4_0`) imports cleanly
        val q4Bytes = makeZip(
            listOf(
                "manifest.json" to """{"version":2,"modelId":"tianshu-qwen3-distil-q4-v3","name":"天枢Q4","architecture":"tianshu-qwen3-distil-q4","quantization":"q4_0"}""".encodeToByteArray(),
                "vocab.txt" to "[CLS]\n[UNK]\n挂\n号\n".encodeToByteArray(),
                "model.q4.mglm" to byteArrayOf(5, 6, 7, 8),
            ),
        )
        val q4Model = store.importArchive(q4Bytes.inputStream()) {}
        assertEquals("tianshu-qwen3-distil-q4-v3", q4Model.modelId)
        assertEquals(q4Model, store.active())

        // 3. ZipSlip, absolute path, unknown entry, and bad manifest all fail without losing active model
        for (badPath in listOf("../escape.txt", "/etc/passwd", "a/b/manifest.json", "evil.bin")) {
            assertThrows(IllegalArgumentException::class.java) {
                store.importArchive(makeZip(listOf(badPath to byteArrayOf(1))).inputStream()) {
                    error("must not reach validator")
                }
            }
        }
        val badManifest = makeZip(
            listOf(
                "manifest.json" to """{"version":2,"modelId":"x","name":"x","architecture":"unknown","quantization":"int8"}""".encodeToByteArray(),
                "vocab.txt" to "[CLS]\n".encodeToByteArray(),
                "model.int8.mglm" to byteArrayOf(1),
            ),
        )
        assertThrows(IllegalArgumentException::class.java) {
            store.importArchive(badManifest.inputStream()) {}
        }
        assertThrows(IllegalStateException::class.java) {
            store.importArchive(validZip(modelId = "m3").inputStream()) { error("self-test failed") }
        }
        assertEquals(q4Model, store.active())
        assertTrue(root.listFiles().orEmpty().none { it.name.startsWith("import-") })

        // 4. Remove frees active model and recover cleans stale temp directories
        root.resolve("import-stale").mkdirs()
        root.resolve("removed-stale").mkdirs()
        assertTrue(store.removeActive())
        assertNull(store.active())
        assertTrue(store.available().isEmpty())
        store.recover()
        assertTrue(root.listFiles().orEmpty().none { it.name.startsWith("import-") || it.name.startsWith("removed-") })
    }

    @Test fun modelRecoveryRefreshesTheRunningSession() {
        val context = org.robolectric.RuntimeEnvironment.getApplication()
        val ops = TextRerankerOperations.get(context)
        ops.models.importArchive(validZip().inputStream()) {}
        context.textRerankerRoot().resolve("active").delete()
        NeuralRerankerSession(activeModel = ops.models::active).use { session ->
            assertFalse(session.isModelReady())
            val listener = session::reloadModel
            ops.observeModelChanges(listener)
            try {
                ops.recover()
                val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
                while (ops.busy && System.nanoTime() < end) {
                    org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
                    Thread.sleep(5)
                }
                assertTrue(ops.models.active() != null)
                assertTrue(session.isModelReady())
            } finally {
                ops.removeModelChangeObserver(listener)
            }
        }
    }

    @Test fun continuousTypingDoesNotReadActiveModelFromDisk() {
        val reads = AtomicInteger()
        val model = TextRerankerModels.Model("id", "fake", "fake", "gpt2-causal-int8", 1, temporary.newFolder())
        var current: TextRerankerModels.Model? = model
        NeuralRerankerSession(activeModel = { reads.incrementAndGet(); current }, openNative = { 1L },
            scoreNative = { _, _, _ -> "[-5.0,-3.0]" }, destroyNative = {}).use { session ->
            assertTrue(session.isModelReady())
            reads.set(0)
            val engine = FakeTwoCandidateEngine()
            repeat(50) {
                engine.key(4)
                session.rerankWithSyncWindow("医院", engine.snapshot().composition) { _, _ -> }
                assertTrue(session.isModelReady())
            }
            assertEquals(0, reads.get())
            current = null
            session.reloadModel()
            assertFalse(session.isModelReady())
            val absentReads = reads.get()
            repeat(50) { assertFalse(session.isModelReady()) }
            assertEquals(absentReads, reads.get())
        }
    }

    @Test fun busyInferenceDoesNotConsumeNextSyncWindow() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val latest = CountDownLatch(1)
        val model = TextRerankerModels.Model("id", "fake", "fake", "gpt2-causal-int8", 1, temporary.newFolder())
        val engine = FakeTwoCandidateEngine().apply { key(4) }
        val comp = engine.snapshot().composition
        val caller = Executors.newSingleThreadExecutor()
        val stale = AtomicInteger()
        NeuralRerankerSession(activeModel = { model }, openNative = { 1L },
            scoreNative = { _, context, _ ->
                if (context == "old") {
                    entered.countDown()
                    release.await(5, TimeUnit.SECONDS)
                }
                "[-5.7,-2.6]"
            }, destroyNative = {}).use { session ->
            try {
                session.rerankWithSyncWindow("old", comp, 0) { _, _ -> stale.incrementAndGet() }
                assertTrue(entered.await(2, TimeUnit.SECONDS))
                val next = caller.submit<NeuralRerankerSession.RerankOutcome?> {
                    session.rerankWithSyncWindow("医院", comp, 2000) { _, _ -> latest.countDown() }
                }
                assertNull(next.get(500, TimeUnit.MILLISECONDS))
                release.countDown()
                assertTrue(latest.await(2, TimeUnit.SECONDS))
                assertEquals(0, stale.get())
            } finally {
                release.countDown()
                caller.shutdownNow()
            }
        }
    }

    @Test fun rankingPreservesPinnedAndPartialCandidates() {
        val pinned = Candidate("置顶", "zhi ding", CandidateKind.Word, 2, pinned = true, score = 50f)
        val cands = listOf(
            pinned,
            Candidate("挂好", "gua hao", CandidateKind.Word, 2, score = 12.2f),
            Candidate("挂号", "gua hao", CandidateKind.Word, 2, score = 11.8f),
            Candidate("刮豪", "gua hao", CandidateKind.Word, 2, score = 10.0f),
            Candidate("挂", "gua", CandidateKind.Character, 1, score = 9.0f),
        )
        val slice = NeuralRerankerSession.competingSlice(cands)
        assertEquals(1 to 4, slice)
        val reranked = NeuralRerankerSession.applyScores(
            cands,
            slots = listOf(1, 2, 3),
            neuralScores = floatArrayOf(-5.7f, -2.6f, -11.5f),
            lambda = 1.6f,
        )
        assertEquals("置顶", reranked[0].text)
        assertEquals("挂号", reranked[1].text)
        assertEquals("挂好", reranked[2].text)
        assertEquals("刮豪", reranked[3].text)
        assertEquals("挂", reranked[4].text)
        val sparse = NeuralRerankerSession.applyScores(
            cands, listOf(1, 3), floatArrayOf(-9f, -0.1f), context = "上文",
        )
        assertEquals(cands[3].text, sparse[1].text)
        assertEquals(cands[2], sparse[2])
        assertEquals(pinned, sparse[0])
    }

    @Test fun coordinatorReranksCandidateBarAndSpaceCommitsRerankedTop() {
        val modelDir = temporary.newFolder()
        val fakeModel = TextRerankerModels.Model("id-1", "fake", "Fake", "gpt2-causal-int8", 1024, modelDir)
        val scoreCalls = AtomicInteger(0)
        val seenContexts = mutableListOf<String>()
        val rerankDone = CountDownLatch(1)

        val reranker = NeuralRerankerSession(
            activeModel = { fakeModel },
            openNative = { 101L },
            scoreNative = { _, ctx, _ ->
                scoreCalls.incrementAndGet()
                synchronized(seenContexts) { seenContexts.add(ctx) }
                // Strongly favor candidate #1 ("挂号") over #0 ("挂好") in hospital context
                if (ctx.contains("医院")) "[-5.7, -2.6]" else "[-3.0, -3.5]"
            },
            destroyNative = {},
            idleMillis = 60_000,
        )

        val stateRef = AtomicReference(KeyboardUiState())
        val worker = Executors.newSingleThreadExecutor()
        val uiQueue = java.util.concurrent.LinkedBlockingQueue<Runnable>()
        val fakeEngine = FakeTwoCandidateEngine()
        val coordinator = InputSessionCoordinator(
            engineFactory = { fakeEngine },
            worker = worker,
            postToUi = { uiQueue.add(Runnable { it() }) },
            render = { _, ui ->
                stateRef.set(ui)
                if (ui.composition.candidates.firstOrNull()?.text == "挂号") {
                    rerankDone.countDown()
                }
            },
            voice = {},
            reportEngineError = {},
            reranker = reranker,
        )

        fun drainUi() {
            while (true) {
                val task = uiQueue.poll(150, TimeUnit.MILLISECONDS) ?: break
                task.run()
            }
        }

        try {
            val connection = RecordingInputConnection("今天去医院")
            val info = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }
            coordinator.start(EditorActionBridge({ connection }, EditorRoute.from(info), 5, 5))
            drainUi()

            // Type keys to enter composition with Stage-1 order [挂好 (12.2), 挂号 (11.8)]
            coordinator.accept(KeyboardAction.Digit(4))
            drainUi()

            // Wait for Stage-2 async rerank callback to post to UI queue and run it
            val deadline = System.currentTimeMillis() + 3000
            while (rerankDone.count > 0 && System.currentTimeMillis() < deadline) {
                uiQueue.poll(50, TimeUnit.MILLISECONDS)?.run()
            }
            assertEquals("挂号", stateRef.get().composition.candidates.firstOrNull()?.text)
            assertTrue(stateRef.get().aiModelActive)
            assertEquals("挂号", stateRef.get().aiPromotedText)
            assertTrue(seenContexts.any { it.endsWith("今天去医院") })

            // Space MUST commit the reranked #1 ("挂号"), NOT Stage-1 #1 ("挂好")!
            coordinator.accept(KeyboardAction.Text(" "))
            drainUi()
            assertEquals("今天去医院挂号", connection.value)

            // Disabling neural rerank skips Stage-2
            val beforeDisabled = scoreCalls.get()
            coordinator.settings(KeyboardSettings(neuralRerankEnabled = false))
            coordinator.accept(KeyboardAction.Digit(4))
            drainUi()
            Thread.sleep(100)
            assertEquals(beforeDisabled, scoreCalls.get())

            // noPersonalizedLearning skips Stage-2 even when enabled
            coordinator.settings(KeyboardSettings(neuralRerankEnabled = true))
            val privateInfo = EditorInfo().apply {
                inputType = InputType.TYPE_CLASS_TEXT
                imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
            }
            val privateConn = RecordingInputConnection("今天去医院")
            coordinator.start(EditorActionBridge({ privateConn }, EditorRoute.from(privateInfo), 5, 5))
            coordinator.accept(KeyboardAction.Digit(4))
            drainUi()
            Thread.sleep(100)
            assertEquals(beforeDisabled, scoreCalls.get())
        } finally {
            coordinator.close()
            reranker.close()
        }
    }

    @Test fun realChineseZipImportsPassesSelfTestDisambiguatesAndMeetsLatencyTarget() {
        val releaseZip = System.getenv("MIGALA_RERANKER_ZIP")
            ?.takeIf { it.isNotBlank() }
            ?.let(::File)
            ?: File("../../../releases/tianshu-qwen3-distil-q4.zip")
        if (!releaseZip.isFile) return

        val store = TextRerankerModels(temporary.newFolder())
        val installed = releaseZip.inputStream().use { store.importArchive(it) }
        assertEquals("tianshu-qwen3-distil-q4-v3", installed.modelId)
        assertNotNull(store.active())

        val reranker = NeuralRerankerSession(activeModel = { store.active() })
        try {
            val hospitalCandidates = listOf(
                Candidate("挂好", "gua hao", CandidateKind.Word, 2, score = 12.2f),
                Candidate("挂号", "gua hao", CandidateKind.Word, 2, score = 11.8f),
                Candidate("刮豪", "gua hao", CandidateKind.Word, 2, score = 10.0f),
                Candidate("寡好", "gua hao", CandidateKind.Word, 2, score = 9.5f),
                Candidate("褂号", "gua hao", CandidateKind.Word, 2, score = 9.0f),
                Candidate("呱号", "gua hao", CandidateKind.Word, 2, score = 8.5f),
            )
            val rerankedHospital = reranker.rerank("今天去医院", hospitalCandidates)
            assertEquals("挂号", rerankedHospital[0].text)

            val meetingCandidates = listOf(
                Candidate("回忆", "hui yi", CandidateKind.Word, 2, score = 12.2f),
                Candidate("会议", "hui yi", CandidateKind.Word, 2, score = 11.8f),
                Candidate("汇意", "hui yi", CandidateKind.Word, 2, score = 10.0f),
                Candidate("回译", "hui yi", CandidateKind.Word, 2, score = 9.5f),
                Candidate("慧意", "hui yi", CandidateKind.Word, 2, score = 9.0f),
                Candidate("晦意", "hui yi", CandidateKind.Word, 2, score = 8.5f),
            )
            val rerankedMeeting = reranker.rerank("参加下午的", meetingCandidates)
            assertEquals("会议", rerankedMeeting[0].text)

            val diag = NeuralRerankerSession.runDiagnostic(installed)
            assertTrue("Diagnostic must pass: $diag", diag.passed)
            assertEquals("挂号", diag.hospitalWinner)
            assertEquals("会议", diag.meetingWinner)
            assertTrue("Diagnostic latency ${diag.latencyMs}ms should be < 25ms", diag.latencyMs < 25f)

            // Direct persistent handle latency measurement (matches IME steady-state)
            val handle = MigalaNative.openReranker(installed.directory.absolutePath)
            try {
                val json = """["挂好","挂号","刮豪","寡好","褂号","呱号"]"""
                // Warmup + populate context KV cache
                MigalaNative.scoreReranker(handle, "今天去医院", json)
                val t0 = System.nanoTime()
                MigalaNative.scoreReranker(handle, "今天去医院", json)
                val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
                assertTrue("JNI 6-candidate rerank took ${elapsedMs}ms (target < 25ms)", elapsedMs < 25.0)
            } finally {
                MigalaNative.destroyReranker(handle)
            }
        } finally {
            reranker.close()
        }
    }

    private class FakeTwoCandidateEngine : SessionEngine {
        private var current = Composition()
        private var lastCommit: String? = null
        private var lastAction = "Composing"

        override fun setMode(mode: ChineseInputMode) = Unit
        override fun setContext(context: String?) = Unit
        override fun key(digit: Int) {
            lastCommit = null
            lastAction = "Composing"
            current = Composition(
                preedit = "gua hao",
                syllableCount = 2,
                rankingSlots = listOf(0, 2),
                candidates = listOf(
                    Candidate("挂好", "gua hao", CandidateKind.Word, 2, score = 12.2f),
                    Candidate("挂", "gua", CandidateKind.Character, 1, score = 10.0f),
                    Candidate("挂号", "gua hao", CandidateKind.Word, 2, score = 11.8f),
                ),
            )
        }
        override fun pinyin(letter: Char) = key(4)
        override fun backspace() = clear()
        override fun clear() {
            current = Composition()
            lastCommit = null
            lastAction = "Cleared"
        }
        override fun select(index: Int) {
            val chosen = current.candidates[index]
            lastCommit = chosen.text
            lastAction = "Commit"
            current = Composition()
        }
        override fun lock(choice: org.zacard.migalaime.spi.PinyinChoice) = Unit
        override fun pin(candidate: Candidate) = Unit
        override fun block(candidate: Candidate) = Unit
        override fun checkpoint() = Unit
        override fun settle(keep: Boolean) = Unit
        override fun refreshDictionary() = Unit
        override fun learn(phrase: ConfirmedPhrase) = Unit
        override fun snapshot() = EngineSnapshot(current, lastCommit, lastAction)
        override fun close() = Unit
    }

    private class RecordingInputConnection(initial: String) : android.view.inputmethod.BaseInputConnection(
        android.view.View(org.robolectric.RuntimeEnvironment.getApplication()),
        true,
    ) {
        private val buffer = StringBuilder(initial)
        private var cursor = initial.length
        val value: String get() = buffer.toString()

        override fun getTextBeforeCursor(n: Int, flags: Int): CharSequence {
            val start = (cursor - n).coerceAtLeast(0)
            return buffer.substring(start, cursor)
        }

        override fun getTextAfterCursor(n: Int, flags: Int): CharSequence {
            val end = (cursor + n).coerceAtMost(buffer.length)
            return buffer.substring(cursor, end)
        }

        override fun getExtractedText(request: android.view.inputmethod.ExtractedTextRequest?, flags: Int): android.view.inputmethod.ExtractedText =
            android.view.inputmethod.ExtractedText().apply {
                text = buffer.toString()
                selectionStart = cursor
                selectionEnd = cursor
            }

        override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
            val s = text?.toString().orEmpty()
            buffer.insert(cursor, s)
            cursor += s.length
            return true
        }
    }
}
