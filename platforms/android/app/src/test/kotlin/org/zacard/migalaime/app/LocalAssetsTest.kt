package org.zacard.migalaime.app

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Looper
import android.text.InputType
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.view.inputmethod.EditorInfo
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.KeyboardAction
import org.zacard.migalaime.spi.KeyboardUiState
import java.io.ByteArrayInputStream
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LocalAssetsTest {
    private val context = RuntimeEnvironment.getApplication()
    private val store = LocalAssetStore(context)
    private val header = "# migala-userdict\t2\n"

    @Test fun bundledToneIndexDistinguishesReadingsAndPreservesNativeSelectionIndex() {
        NativeSessionEngine.open(context).use { engine ->
            listOf(4, 6, 9, 4).forEach(engine::key)
            val candidates = engine.snapshot().composition.candidates
            val meeting = candidates.indexOfFirst { it.text == "会议" && it.consumedSyllables == 2 }
            assertTrue(meeting >= 0)
            assertEquals("回忆", candidates.first().text)
            assertEquals(2, MigalaNative.candidateTones(candidates.first().text, candidates.first().pinyin, 0))
            assertEquals(8, MigalaNative.candidateTones(candidates[meeting].text, candidates[meeting].pinyin, 0))
            engine.select(meeting)
            assertEquals("会议", engine.snapshot().committed)
        }
    }

    @Test fun bundledToneLicensesAndUnknownPhraseReadingAreAvailable() {
        for ((file, year) in listOf("LICENSE-pinyin-data" to "2016", "LICENSE-phrase-pinyin-data" to "2017")) {
            val notice = context.assets.open(file).bufferedReader().use { it.readText() }
            assertTrue(notice.contains("$year mozillazg"))
            assertTrue(notice.contains("Permission is hereby granted"))
        }
        NativeSessionEngine.open(context).use { engine ->
            listOf(8, 6, 3, 8).forEach(engine::key)
            val persuade = engine.snapshot().composition.candidates.first { it.text == "说服" && it.pinyin == "shui fu" }
            assertEquals(0, MigalaNative.candidateTones(persuade.text, persuade.pinyin, 0))
            assertEquals(1, MigalaNative.candidateTones("说服", "shuo fu", 0))
            assertEquals(16, MigalaNative.candidateTones("妈妈", "ma ma", 1))
        }
    }

    @Test fun legacySchemeMovesZeroFinalsToEightOnReadAndImport() {
        val original = store.scheme().json
        val legacy = org.json.JSONObject(original).apply {
            getJSONObject("finals").apply {
                put("8", org.json.JSONArray(listOf("un", "iu", "eng")))
                put("0", org.json.JSONArray(listOf("u", "v", "ei")))
            }
        }.toString()
        val saved = context.filesDir.resolve("custom-scheme.json")
        saved.writeText(legacy)
        val upgraded = store.scheme()
        assertEquals("un iu eng u ü ei", upgraded.hints?.digits?.get(8)?.finals)
        assertEquals(legacy, saved.readText())
        store.installScheme(legacy.byteInputStream())
        assertEquals(upgraded.json, saved.readText())
        NativeSessionEngine.open(context).use { engine ->
            engine.key(6)
            engine.key(8)
            assertTrue(engine.snapshot().composition.pinyinChoices.any { it.spelling == "nü" })
        }
    }

    @Test fun schemeUsesCanonicalRustValidationAndChangesActualDecoding() {
        val original = store.scheme()
        val custom = swappedScheme(original.json)
        repeat(2) { store.installScheme(custom.byteInputStream()) }
        assertEquals(custom, store.scheme().json)
        NativeSessionEngine.open(context).use { engine ->
            assertEquals("ong ou ing", engine.schemeHints?.digits?.get(2)?.finals)
            for (digit in listOf(8, 2, 4, 6)) engine.key(digit)
            assertTrue(engine.snapshot().composition.candidates.any { it.text == "中国" })
        }
        for (bad in listOf("{}", custom.replace("\"version\": 1", "\"version\": 2"),
            custom.replace("\"ou\"", "\"ong\""), custom.dropLast(2), " ".repeat(65_537))) {
            assertThrows(Exception::class.java) { store.installScheme(bad.byteInputStream()) }
            assertEquals(custom, store.scheme().json)
        }
        assertThrows(IOException::class.java) {
            store.installScheme(object : ByteArrayInputStream(original.json.toByteArray()) {
                override fun close() { throw IOException("document stream failed on close") }
            })
        }
        assertEquals(custom, store.scheme().json)
        val saved = context.filesDir.resolve("custom-scheme.json")
        saved.writeText("{")
        assertEquals(original.copy(usingFallback = true), store.scheme())
        assertTrue(saved.isFile)
        repeat(2) { store.useDefaultScheme() }
        assertEquals(original, store.scheme())
    }

    @Test fun focusedCompositionKeepsItsSchemeUntilNextInputSession() {
        val executor = Executors.newSingleThreadExecutor()
        val ui = java.util.concurrent.LinkedBlockingQueue<() -> Unit>()
        var shown = KeyboardUiState()
        val coordinator = InputSessionCoordinator({ NativeSessionEngine.open(context) }, executor, { ui.add(it) },
            { _, state -> shown = state }, {}, { error("Native session failed") })
        fun drain() {
            executor.submit {}.get(5, TimeUnit.SECONDS)
            while (true) (ui.poll() ?: break).invoke()
        }
        fun start(revision: Long) {
            val input = RecordingInput()
            val route = EditorRoute.from(EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT })
            coordinator.start(EditorActionBridge({ input }, route, 0, 0), revision)
            drain()
        }
        fun digits(vararg values: Int) {
            values.forEach { coordinator.accept(KeyboardAction.Digit(it)) }
            drain()
        }
        coordinator.use {
            start(0)
            digits(8, 1)
            store.installScheme(swappedScheme(store.scheme().json).byteInputStream())
            digits(4, 6)
            assertTrue(shown.composition.candidates.any { it.text == "中国" })
            restore("试验新词\tzhong guo\t18\t1\t0\t0\n")
            coordinator.userDictionaryChanged()
            drain()
            assertTrue(shown.composition.candidates.any { it.text == "试验新词" })
            start(1)
            assertFalse(shown.composition.active)
            assertEquals("ong ou ing", shown.schemeHints?.digits?.get(2)?.finals)
            digits(8, 2, 4, 6)
            assertTrue(shown.composition.candidates.any { it.text == "中国" })
            store.useDefaultScheme()
            start(2)
            assertNull(shown.schemeHints)
            digits(8, 1, 4, 6)
            assertTrue(shown.composition.candidates.any { it.text == "中国" })
        }
    }

    @Test fun backupRestoreIsLosslessAndRejectsChangedOrTruncatedDocuments() {
        restore("重\tchong\t4\t1\t0\t123\n行\thang\t2\t0\t1\t456\n")
        val backup = store.backupDictionary()
        val before = backup.decodeToString()
        assertTrue(before.lines()[1].startsWith("# migala-sha256 "))
        repeat(2) { store.restoreDictionary(backup.inputStream()) }
        assertArrayEquals(backup, store.backupDictionary())
        for (bad in listOf(before.replace("\t456\n", "\t457\n"), before.substringBefore("行\t"),
            header + "早\tzao\t2\t0\t0\t0\n坏\tbad\t0\t0\t0\t0\n",
            header + "重\tCHONG\t5\t0\t0\t0\n重\tchong\t9\t0\t0\t0\n")) {
            assertThrows(Exception::class.java) { store.restoreDictionary(bad.byteInputStream()) }
            assertArrayEquals(backup, store.backupDictionary())
        }
        assertThrows(Exception::class.java) { store.restoreDictionary(byteArrayOf(0xc3.toByte()).inputStream()) }
        assertArrayEquals(backup, store.backupDictionary())
        val path = context.filesDir.resolve(LocalAssetStore.UserDictionaryFile).absolutePath
        val restoredPath = context.filesDir.resolve("restored.sqlite3").absolutePath
        MigalaNative.restoreUserDict(restoredPath, before)
        assertEquals(MigalaNative.backupUserDict(path), MigalaNative.backupUserDict(restoredPath))
    }

    @Test fun concurrentRestoreKeepsLearningAndLocalFlagsWithoutReplacingDatabase() {
        restore("重\tchong\t7\t1\t0\t1\n")
        val worker = Executors.newSingleThreadExecutor()
        try {
            val existingEngine = NativeSessionEngine.open(context)
            existingEngine.use { engine ->
                val merge = worker.submit {
                    repeat(25) { restore("重\tchong\t1\t0\t1\t0\n九\tjiu\t1\t0\t0\t0\n九\tjiu\t1\t0\t0\t0\n") }
                    store.restoreDictionary("# migala-userdict\t1\n重\tzhong\t5\t0\t1\n".byteInputStream())
                }
                repeat(25) { engine.learn(ConfirmedPhrase("重", "chong")) }
                merge.get(5, TimeUnit.SECONDS)
                val tsv = store.backupDictionary().decodeToString()
                assertTrue(tsv.contains("重\tchong\t32\t1\t0\t"))
                assertTrue(tsv.contains("重\tzhong\t5\t0\t1\t0\n"))
                assertEquals(1, tsv.lines().count { it == "九\tjiu\t1\t0\t0\t0" })
            }
        } finally { worker.shutdownNow() }
    }

    @Test fun restoreRejectsMisplacedDuplicateAndMalformedChecksumBeforeMergingAnyRows() {
        restore("重\tchong\t4\t1\t1\t123\n")
        val before = store.backupDictionary()
        val newRow = "早\tzao\t2\t0\t0\t0\n"
        val payload = header + newRow + "九\tjiu\t1\t0\t0\t0\n"
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(payload.toByteArray())
            .joinToString("") { "%02x".format(it) }
        val comment = "# migala-sha256 $digest\n"
        val valid = payload.replaceFirst(header, header + comment)
        val corruptions = listOf(
            // The published reproduction: a normal comment displaces the declaration.
            valid.replaceFirst(header, header + "# added comment\n") + "一\tyi\t1\t0\t0\t0\n",
            payload + comment,
            valid + comment,
            valid.replace(comment, comment + comment),
            valid.replace(digest, digest.dropLast(1)),
            valid.replace(digest, "g".repeat(64)),
            valid.replace(comment, "# migala-sha256\n"),
            valid.replace(comment, "#\tmigala-sha256 $digest\n"),
            valid.replace("migala-sha256", "MIGALA-SHA256"),
            valid.replace("# migala-sha256", " # migala-sha256"),
            valid.substringBefore("九\t"),
            valid.replace("九\tjiu\t1", "九\tjiu\t9"),
        )
        for (corrupt in corruptions) {
            assertThrows(IllegalArgumentException::class.java) { store.restoreDictionary(corrupt.byteInputStream()) }
            assertArrayEquals(before, store.backupDictionary())
        }

        store.restoreDictionary(valid.byteInputStream())
        val imported = store.backupDictionary()
        assertTrue(imported.decodeToString().contains(newRow))
        store.restoreDictionary(valid.byteInputStream())
        assertArrayEquals(imported, store.backupDictionary())
        store.restoreDictionary("# migala-userdict\t1\n行\thang\t2\t1\t0\n".byteInputStream())
        restore("重\tchong\t9\t0\t0\t0\n一\tyi\t3\t0\t1\t42\n")
        val merged = store.backupDictionary().decodeToString()
        assertTrue(merged.contains("行\thang\t2\t1\t0\t0\n"))
        assertTrue(merged.contains("一\tyi\t3\t0\t1\t42\n"))
        assertTrue(merged.contains("重\tchong\t4\t1\t1\t123\n"))
    }

    @Test fun settingsUsesLocalSafAndRecreatedActivityObservesOperation() {
        val controller = Robolectric.buildActivity(MainActivity::class.java).setup()
        val activity = controller.get()
        val operations = LocalAssetOperations.get(activity)
        awaitIdle(operations)
        findButton(activity, "导出当前键位 JSON").performClick()
        val request = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Intent.ACTION_CREATE_DOCUMENT, request.intent.action)
        assertTrue(request.intent.getBooleanExtra(Intent.EXTRA_LOCAL_ONLY, false))
        assertTrue(request.intent.hasCategory(Intent.CATEGORY_OPENABLE))
        assertEquals("migala3.json", request.intent.getStringExtra(Intent.EXTRA_TITLE))
        assertFalse(operations.beginPicker(LocalAssetOperations.Action.ImportScheme))
        assertFalse(operations.resetScheme())
        val file = context.cacheDir.resolve("export.json").apply { createNewFile() }
        val uri = Uri.fromFile(file)
        shadowOf(activity).receiveResult(request.intent, Activity.RESULT_OK, Intent().setData(uri))
        assertTrue(operations.busy)
        assertFalse(operations.resetScheme())
        controller.recreate()
        assertEquals(!operations.busy, findButton(controller.get(), "导入键位 JSON").isEnabled)
        awaitIdle(operations)
        assertEquals("键位已导出", operations.message)
        assertEquals(store.scheme().json, file.readText())
        assertTrue(findButton(controller.get(), "导入键位 JSON").isEnabled)
        controller.pause().stop().destroy()
    }

    private fun restore(rows: String) = store.restoreDictionary((header + rows).byteInputStream())

    private fun swappedScheme(json: String) = json.replace("米旮旯3", "测试键位")
        .replace("\"1\": [\"ong\", \"ou\", \"ing\"]", "\"1\": [\"a\", \"iang\", \"ai\"]")
        .replace("\"2\": [\"a\", \"iang\", \"ai\"]", "\"2\": [\"ong\", \"ou\", \"ing\"]")

    private fun awaitIdle(operations: LocalAssetOperations) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (operations.busy && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.yield()
        }
        assertFalse(operations.busy)
    }

    private fun findButton(activity: Activity, label: String): Button {
        fun descendants(view: View): Sequence<View> = sequence {
            yield(view)
            if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(descendants(view.getChildAt(index)))
        }
        return descendants(activity.window.decorView).filterIsInstance<Button>().single { it.text == label }
    }
}
