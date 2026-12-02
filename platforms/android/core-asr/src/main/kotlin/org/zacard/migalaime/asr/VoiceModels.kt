package org.zacard.migalaime.asr

import android.util.AtomicFile
import java.io.File
import java.io.InputStream
import java.nio.channels.FileChannel
import java.nio.channels.OverlappingFileLockException
import java.nio.file.Files
import java.nio.file.StandardOpenOption
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.zip.ZipInputStream

class VoiceModels(private val root: File) {
    data class Model(val id: String, val family: String, val directory: File)

    private val pointer = AtomicFile(root.resolve("active"))

    class ValidationStillRunning : IllegalStateException("Model verifier has not exited")

    fun active(): Model? = synchronized(lock) {
        runCatching { read(pointer.readFully().decodeToString().trim()) }.getOrNull()
    }

    fun available(): List<Model> = synchronized(lock) {
        root.listFiles().orEmpty().mapNotNull { read(it.name) }.sortedBy { it.id }
    }

    fun importArchive(source: InputStream, validate: (File) -> Unit): Model = synchronized(transactions) {
        check(root.mkdirs() || root.isDirectory)
        val id = UUID.randomUUID().toString()
        val staging = Files.createTempDirectory(root.toPath(), "import-").toFile()
        val target = root.resolve(id)
        var canDelete = true
        try {
            unpack(source, staging)
            family(staging)
            validate(staging)
            synchronized(lock) {
                Files.move(staging.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
                try {
                    setActive(id)
                } catch (failure: Exception) {
                    target.deleteRecursively()
                    throw failure
                }
                checkNotNull(read(id))
            }
        } catch (failure: ValidationStillRunning) {
            canDelete = false
            throw failure
        } finally {
            if (canDelete) staging.deleteRecursively()
        }
    }

    fun activate(id: String) = synchronized(transactions) { setActive(id) }

    private fun setActive(id: String) = synchronized(lock) {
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

    fun remove(id: String) = synchronized(transactions) { removeInstalled(id) }

    private fun removeInstalled(id: String) = synchronized(modelFiles) {
        val retired = synchronized(lock) {
            val model = requireNotNull(read(id))
            val wasActive = active()?.id == id
            val retired = root.resolve("removed-$id")
            Files.move(model.directory.toPath(), retired.toPath(), StandardCopyOption.ATOMIC_MOVE)
            if (wasActive) {
                try {
                    restoreActive()
                } catch (failure: Exception) {
                    Files.move(retired.toPath(), model.directory.toPath(), StandardCopyOption.ATOMIC_MOVE)
                    throw failure
                }
            }
            retired
        }
        check(retired.deleteRecursively())
        Unit
    }

    /** Serialized with mutations and the validation process before touching abandoned files. */
    fun recover() = synchronized(transactions) {
        if (!root.isDirectory) return@synchronized
        withValidationAccess(root) {
            root.listFiles().orEmpty().filter {
                it.name.startsWith("import-") || it.name.startsWith("removed-")
            }.forEach { check(it.deleteRecursively()) }
            if (active() == null) restoreActive()
        }
    }

    private fun restoreActive() {
        val previous = available().maxByOrNull { it.directory.lastModified() }
        if (previous == null) pointer.delete() else setActive(previous.id)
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
        var topFolder: String? = null
        var sawFlat = false
        val buffer = ByteArray(64 * 1024)
        ZipInputStream(source.buffered()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val rawName = entry.name.replace('\\', '/')
                require(!rawName.startsWith("/") && !rawName.split('/').contains("..")) { "Unsafe ZIP entry path" }
                if (entry.isDirectory || rawName.startsWith("__MACOSX/") || rawName.endsWith("/.DS_Store") || rawName == ".DS_Store") {
                    zip.closeEntry()
                    continue
                }
                val parts = rawName.split('/').filter { it.isNotEmpty() }
                val fileName = when (parts.size) {
                    1 -> {
                        require(topFolder == null) { "Mixed root and nested ZIP entries" }
                        sawFlat = true
                        parts[0]
                    }
                    2 -> {
                        require(!sawFlat) { "Mixed root and nested ZIP entries" }
                        val folder = parts[0]
                        if (topFolder == null) topFolder = folder
                        require(topFolder == folder) { "Multiple top-level folders in model ZIP" }
                        parts[1]
                    }
                    else -> throw IllegalArgumentException("Unsupported nested ZIP entry path")
                }
                val limit = allowed[fileName]
                require(limit != null && names.add(fileName)) { "Unsupported or duplicate ZIP entry" }
                var size = 0L
                staging.resolve(fileName).outputStream().buffered().use { output ->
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
        private val transactions = Any()
        private val modelFiles = Any()


        private fun <T> withValidationAccess(root: File, operation: () -> T): T =
            validationLease(root).use { operation() }

        /** The validation process holds this lease until process death. */
        fun validationLease(root: File): java.io.Closeable {
            val channel = FileChannel.open(root.resolve(".validation.lock").toPath(), StandardOpenOption.CREATE,
                StandardOpenOption.WRITE)
            try {
                if (channel.tryLock() == null) throw ValidationStillRunning()
                return channel
            } catch (failure: Exception) {
                channel.close()
                if (failure is OverlappingFileLockException) throw ValidationStillRunning()
                throw failure
            }
        }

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
