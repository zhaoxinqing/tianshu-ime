package org.zacard.migalaime.app

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.zacard.migalaime.asr.VoiceModels
import java.io.ByteArrayOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

internal fun voiceZip(vararg names: String): ByteArray = ByteArrayOutputStream().also { bytes ->
    ZipOutputStream(bytes).use { zip ->
        names.forEach { name ->
            zip.putNextEntry(ZipEntry(name))
            zip.write(byteArrayOf(1, 2, 3))
            zip.closeEntry()
        }
    }
}.toByteArray()

internal fun senseFixture() = voiceZip("model.int8.onnx", "silero_vad.onnx", "tokens.txt")

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class VoiceModelsTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test fun failedImportKeepsActiveAndDiscardsStaging() {
        val root = temporary.newFolder()
        val store = VoiceModels(root)
        val previous = store.importArchive(senseFixture().inputStream()) { assertEquals("SenseVoice", VoiceModels.family(it)) }
        assertThrows(IllegalStateException::class.java) {
            store.importArchive(senseFixture().inputStream()) { error("synthetic self-test failure") }
        }
        for (path in listOf("../escape", "/escape", "bad/model.int8.onnx")) {
            assertThrows(IllegalArgumentException::class.java) {
                store.importArchive(voiceZip(path).inputStream()) { fail("invalid ZIP reached inference") }
            }
        }
        assertEquals(previous, store.active())
        assertEquals(listOf(previous), store.available())
        assertTrue(root.listFiles().orEmpty().none { it.name.startsWith("import-") })
    }

    @Test fun switchAndRemoveBothFamilies() {
        val store = VoiceModels(temporary.newFolder())
        val sense = store.importArchive(senseFixture().inputStream()) {}
        val whisper = store.importArchive(voiceZip("encoder.int8.onnx", "decoder.int8.onnx", "silero_vad.onnx", "tokens.txt").inputStream()) {}
        assertEquals("Whisper", store.active()?.family)
        store.activate(sense.id)
        assertEquals(sense, store.active())
        store.remove(sense.id)
        assertEquals(whisper, store.active())
        store.remove(whisper.id)
        assertNull(store.active())
        assertTrue(store.available().isEmpty())
    }
}
