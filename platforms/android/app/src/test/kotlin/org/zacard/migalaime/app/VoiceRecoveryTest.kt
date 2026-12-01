package org.zacard.migalaime.app

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.asr.VoiceCapture
import org.zacard.migalaime.asr.VoiceModels
import org.zacard.migalaime.asr.VoiceSession
import org.zacard.migalaime.spi.AsrEngineProvider
import org.zacard.migalaime.spi.AsrMode
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34])
class VoiceRecoveryTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test fun finishDrainsThePositiveTailAndCancelDiscardsIt() {
        val store = VoiceModels(temporary.newFolder())
        val model = store.importArchive(senseFixture().inputStream()) {}
        for (cancel in listOf(false, true)) {
            val loading = CountDownLatch(1)
            val loaded = CountDownLatch(1)
            val stopped = CountDownLatch(1)
            val readingTail = CountDownLatch(1)
            val released = CountDownLatch(1)
            val closed = CountDownLatch(1)
            val frames = mutableListOf<Pair<Short, Int>>()
            val finished = AtomicInteger()
            val ended = CountDownLatch(1)
            val engine = object : TestEngine() {
                override fun load(modelDirectory: File) { loading.countDown(); await(loaded) }
                override fun append(samples: ShortArray) { frames += samples[0] to samples.size }
                override fun finish(): String { finished.incrementAndGet(); return "" }
                override fun close() = closed.countDown()
            }
            VoiceSession(createEngine = { engine }, capture = {
                object : VoiceCapture {
                    private var reads = 0
                    override fun read(buffer: ShortArray): Int {
                        reads++
                        buffer.fill(reads.toShort())
                        if (reads < 3) return buffer.size
                        readingTail.countDown()
                        await(stopped)
                        return 320
                    }
                    override fun stop() = stopped.countDown()
                    override fun close() = released.countDown()
                }
            }).use { session ->
                val run = session.start(model, AsrMode.PushToTalk, {}, {}, { ended.countDown() })
                try {
                    await(loading)
                    await(readingTail)
                    if (cancel) run.cancel() else run.finish()
                    await(released)
                } finally { loaded.countDown() }
                if (!cancel) await(ended)
            }
            await(closed)
            assertEquals(if (cancel) emptyList() else listOf(1.toShort() to 800, 2.toShort() to 800, 3.toShort() to 320), frames)
            assertEquals(if (cancel) 0 else 1, finished.get())
            assertEquals(if (cancel) 1L else 0L, ended.count)
        }
    }

    @Test fun rapidRestartCoalescesPendingCaptureAndInferenceDuringSlowStartup() {
        val model = VoiceModels(temporary.newFolder()).importArchive(senseFixture().inputStream()) {}
        val opening = CountDownLatch(1)
        val allowOpen = CountDownLatch(1)
        val loading = CountDownLatch(1)
        val allowLoad = CountDownLatch(1)
        val latestFrame = CountDownLatch(1)
        val opens = AtomicInteger()
        val starts = AtomicInteger()
        val ends = LinkedBlockingQueue<VoiceSession.End>()
        val results = LinkedBlockingQueue<String>()
        val engine = object : TestEngine() {
            override fun load(modelDirectory: File) { loading.countDown(); await(allowLoad) }
            override fun start(mode: AsrMode, onSegment: (String) -> Unit) { starts.incrementAndGet() }
            override fun append(samples: ShortArray) { assertEquals(2.toShort(), samples[0]); latestFrame.countDown() }
            override fun finish() = "latest"
        }
        VoiceSession(createEngine = { engine }, capture = {
            val id = opens.incrementAndGet()
            if (id == 1) { opening.countDown(); await(allowOpen) }
            object : VoiceCapture {
                private val stopped = CountDownLatch(1)
                private var sent = false
                override fun read(buffer: ShortArray): Int {
                    if (sent) { await(stopped); return -1 }
                    sent = true
                    buffer.fill(id.toShort())
                    return buffer.size
                }
                override fun stop() = stopped.countDown()
                override fun close() = Unit
            }
        }).use { session ->
            fun start() = session.start(model, AsrMode.PushToTalk, { results.add(it) }, {}, { ends.add(it) })
            try {
                start()
                await(opening)
                await(loading)
                repeat(40) { start().cancel() }
                val current = start()
                allowOpen.countDown()
                allowLoad.countDown()
                await(latestFrame)
                current.finish()
                assertEquals(VoiceSession.End.Finished, ends.poll(5, TimeUnit.SECONDS))
                assertEquals(listOf("latest"), results.toList())
                assertEquals(2, opens.get())
                assertEquals(1, starts.get())
                assertTrue(ends.isEmpty())
            } finally {
                allowOpen.countDown()
                allowLoad.countDown()
            }
        }
    }

    @Test fun settingsObserversShareBusyStateAndNewSelectionFollowsEarlierImport() {
        val store = VoiceModels(temporary.newFolder())
        val original = store.importArchive(senseFixture().inputStream()) {}
        val ui = LinkedBlockingQueue<() -> Unit>()
        val operations = VoiceModelOperations(store) { ui.add(it) }
        val entered = CountDownLatch(1)
        val publish = CountDownLatch(1)
        val first = mutableListOf<Boolean>()
        val second = mutableListOf<Boolean>()
        val oldScreen: () -> Unit = { first += operations.busy }
        operations.observe(oldScreen)
        assertTrue(operations.submit("imported", "failed") { models ->
            models.importArchive(senseFixture().inputStream()) { entered.countDown(); await(publish) }
        })
        try {
            await(entered)
            operations.removeObserver(oldScreen)
            operations.observe { second += operations.busy }
            assertFalse(operations.submit("selected", "failed") { it.activate(original.id) })
            assertEquals(original, store.active())
        } finally { publish.countDown() }
        checkNotNull(ui.poll(5, TimeUnit.SECONDS)).invoke()
        assertEquals(listOf(false, true), first)
        assertEquals(listOf(true, false), second)
        assertNotEquals(original, store.active())
        assertTrue(operations.submit("selected", "failed") { it.activate(original.id) })
        checkNotNull(ui.poll(5, TimeUnit.SECONDS)).invoke()
        assertEquals(original, store.active())
    }

    @Test fun timeoutStopsAndWaitsForVerifierDeathBeforeStagingCanBeRemoved() {
        val store = VoiceModels(temporary.newFolder())
        val original = store.importArchive(senseFixture().inputStream()) {}
        val root = original.directory.parentFile!!
        val exchange = ValidationExchange()
        lateinit var death: () -> Unit
        var stopRequests = 0
        val lease = VoiceModels.validationLease(root)
        try {
            exchange.connect({ death = it }, {}, { stopRequests++ })
            assertThrows(VoiceModels.ValidationStillRunning::class.java) {
                store.importArchive(senseFixture().inputStream()) {
                    exchange.await(0, TimeUnit.MILLISECONDS, 0) { stop -> stop() }
                }
            }
            assertEquals(1, stopRequests)
            assertFalse(exchange.hasExited())
            assertThrows(VoiceModels.ValidationStillRunning::class.java) { store.recover() }
            assertTrue(root.listFiles().orEmpty().any { it.name.startsWith("import-") })
            assertEquals(original, store.active())
        } finally { lease.close(); death() }
        assertTrue(exchange.hasExited())
        store.recover()
        assertTrue(root.listFiles().orEmpty().none { it.name.startsWith("import-") })
        val retry = ValidationExchange()
        lateinit var retryDeath: () -> Unit
        retry.connect({ retryDeath = it }, { retry.result(true) }, { retryDeath() })
        val recovered = store.importArchive(senseFixture().inputStream()) {
            assertTrue(retry.await(0, TimeUnit.MILLISECONDS, 0) { stop -> stop() })
        }
        assertEquals(recovered, store.active())
    }

    @Test fun recoveryCleansAbandonedFilesAndRepairsInvalidActivePointer() {
        val root = temporary.newFolder()
        val store = VoiceModels(root)
        val original = store.importArchive(senseFixture().inputStream()) {}
        root.resolve("active").writeText("unknown")
        root.resolve("import-interrupted").mkdir()
        root.resolve("removed-interrupted").mkdir()
        store.recover()
        assertEquals(original, store.active())
        assertEquals(listOf(original.id, ".validation.lock", "active").sorted(), root.list().orEmpty().sorted())
    }

    private open class TestEngine : AsrEngineProvider {
        override fun load(modelDirectory: File) = Unit
        override fun start(mode: AsrMode, onSegment: (String) -> Unit) = Unit
        override fun append(samples: ShortArray) = Unit
        override fun finish() = ""
        override fun cancel() = Unit
        override fun close() = Unit
    }

    private fun await(latch: CountDownLatch) = assertTrue(latch.await(5, TimeUnit.SECONDS))
}
