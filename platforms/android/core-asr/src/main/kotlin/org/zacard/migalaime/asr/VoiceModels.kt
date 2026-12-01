package org.zacard.migalaime.asr

import android.util.AtomicFile
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.zip.ZipInputStream

class VoiceModels(private val root: File) {
    data class Model(val id: String, val family: String, val directory: File)

    private val pointer = AtomicFile(root.resolve("active"))

    fun active(): Model? = synchronized(lock) {
        runCatching { read(pointer.readFully().decodeToString().trim()) }.getOrNull()
    }

    fun available(): List<Model> = synchronized(lock) {
        root.listFiles().orEmpty().mapNotNull { read(it.name) }.sortedBy { it.id }
    }

    fun importArchive(source: InputStream, validate: (File) -> Unit): Model {
        check(root.mkdirs() || root.isDirectory)
        val id = UUID.randomUUID().toString()
        val staging = Files.createTempDirectory(root.toPath(), "import-").toFile()
        val target = root.resolve(id)
        try {
            unpack(source, staging)
            family(staging)
            validate(staging)
            return synchronized(lock) {
                Files.move(staging.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
                try {
                    activate(id)
                } catch (failure: Exception) {
                    target.deleteRecursively()
                    throw failure
                }
                checkNotNull(read(id))
            }
        } finally {
            staging.deleteRecursively()
        }
    }

    fun activate(id: String) = synchronized(lock) {
        requireNotNull(read(id))
        val output = pointer.startWrite()
        try {
            output.write(id.encodeToByteArray())
            pointer.finishWrite(output)
        } catch (failure: Exception) {
            pointer.failWrite(output)
            throw failure
        }
    }

    fun remove(id: String) = synchronized(modelFiles) {
        val retired = synchronized(lock) {
            val model = requireNotNull(read(id))
            if (active()?.id == id) {
                val other = available().firstOrNull { it.id != id }
                if (other == null) pointer.delete() else activate(other.id)
            }
            val retired = root.resolve("removed-$id")
            Files.move(model.directory.toPath(), retired.toPath(), StandardCopyOption.ATOMIC_MOVE)
            retired
        }
        check(retired.deleteRecursively())
        Unit
    }

    private fun read(id: String): Model? {
        if (!idPattern.matches(id)) return null
        val directory = root.resolve(id)
        if (!directory.isDirectory) return null
        return runCatching { Model(id, family(directory), directory) }.getOrNull()
    }

    private fun unpack(source: InputStream, staging: File) {
        val names = mutableSetOf<String>()
        var total = 0L
        val buffer = ByteArray(64 * 1024)
        ZipInputStream(source.buffered()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val limit = allowed[entry.name]
                require(!entry.isDirectory && limit != null && names.add(entry.name)) { "Unsupported or duplicate ZIP entry" }
                var size = 0L
                staging.resolve(entry.name).outputStream().buffered().use { output ->
                    while (true) {
                        val count = zip.read(buffer)
                        if (count < 0) break
                        size += count
                        total += count
                        require(size <= limit && total <= MAX_ARCHIVE) { "Model archive is too large" }
                        output.write(buffer, 0, count)
                    }
                }
                require(size > 0) { "Empty model entry" }
                zip.closeEntry()
            }
        }
    }

    companion object {
        private val lock = Any()
        private val modelFiles = Any()

        internal fun loadInstalled(model: Model, load: (File) -> Unit) = synchronized(modelFiles) {
            require(model.family == family(model.directory))
            load(model.directory)
        }
        private val idPattern = Regex("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
        private const val MAX_ARCHIVE = 900L * 1024 * 1024
        private val allowed = mapOf(
            "model.int8.onnx" to MAX_ARCHIVE, "encoder.int8.onnx" to MAX_ARCHIVE, "decoder.int8.onnx" to MAX_ARCHIVE,
            "tokens.txt" to 8L * 1024 * 1024, "silero_vad.onnx" to 8L * 1024 * 1024,
        )

        fun family(directory: File): String {
            val entries = directory.listFiles().orEmpty().filter { it.isFile && it.length() > 0 }.map { it.name }.toSet()
            val common = setOf("tokens.txt", "silero_vad.onnx")
            return when (entries) {
                common + "model.int8.onnx" -> "SenseVoice"
                common + setOf("encoder.int8.onnx", "decoder.int8.onnx") -> "Whisper"
                else -> throw IllegalArgumentException("Incomplete model package")
            }
        }
    }
}
