package org.zacard.migalaime.app

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.AtomicFile
import org.json.JSONObject
import org.zacard.migalaime.spi.MigalaNative
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.concurrent.Executors
import java.util.zip.ZipInputStream

internal fun Context.textRerankerRoot() = noBackupFilesDir.resolve("text-reranker-models")

internal class TextRerankerModels(private val root: File) {
    data class Model(
        val id: String,
        val modelId: String,
        val name: String,
        val architecture: String,
        val sizeBytes: Long,
        val directory: File,
    )

    private val pointer = AtomicFile(root.resolve("active"))

    fun active(): Model? = synchronized(lock) {
        runCatching { read(pointer.readFully().decodeToString().trim()) }.getOrNull()
    }

    fun available(): List<Model> = synchronized(lock) {
        root.listFiles().orEmpty().mapNotNull { read(it.name) }.sortedBy { it.id }
    }

    fun importArchive(source: InputStream, validate: (File) -> Unit = ::defaultValidate): Model = synchronized(transactions) {
        check(root.mkdirs() || root.isDirectory)
        val id = UUID.randomUUID().toString()
        val staging = Files.createTempDirectory(root.toPath(), "import-").toFile()
        val target = root.resolve(id)
        try {
            unpack(source, staging)
            readManifest(staging)
            validate(staging)
            val previousActive = active()
            synchronized(lock) {
                Files.move(staging.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
                try {
                    setActive(id)
                } catch (failure: Exception) {
                    target.deleteRecursively()
                    throw failure
                }
            }
            // Keep storage lean: retire replaced model once new active model is atomically installed.
            if (previousActive != null && previousActive.id != id) {
                runCatching { removeDir(previousActive.directory, previousActive.id) }
            }
            checkNotNull(read(id))
        } finally {
            staging.deleteRecursively()
        }
    }

    fun removeActive(): Boolean = synchronized(transactions) {
        val current = active() ?: return@synchronized false
        val retired = synchronized(lock) {
            pointer.delete()
            val retired = root.resolve("removed-${current.id}")
            Files.move(current.directory.toPath(), retired.toPath(), StandardCopyOption.ATOMIC_MOVE)
            retired
        }
        retired.deleteRecursively()
        true
    }

    fun recover() = synchronized(transactions) {
        if (!root.isDirectory) return@synchronized
        root.listFiles().orEmpty().filter {
            it.name.startsWith("import-") || it.name.startsWith("removed-")
        }.forEach { it.deleteRecursively() }
        if (active() == null) {
            val latest = available().maxByOrNull { it.directory.lastModified() }
            if (latest != null) setActive(latest.id) else pointer.delete()
        }
    }

    private fun removeDir(dir: File, id: String) {
        val retired = root.resolve("removed-$id")
        Files.move(dir.toPath(), retired.toPath(), StandardCopyOption.ATOMIC_MOVE)
        retired.deleteRecursively()
    }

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

    private fun read(id: String): Model? {
        if (!idPattern.matches(id)) return null
        val directory = root.resolve(id)
        if (!directory.isDirectory) return null
        return runCatching {
            val manifest = readManifest(directory)
            val size = directory.listFiles().orEmpty().filter { it.isFile }.sumOf { it.length() }
            Model(id, manifest.modelId, manifest.name, manifest.architecture, size, directory)
        }.getOrNull()
    }

    private data class Manifest(val modelId: String, val name: String, val architecture: String)

    private fun readManifest(directory: File): Manifest {
        val present = directory.listFiles().orEmpty().filter { it.isFile && it.length() > 0 }.map { it.name }.toSet()
        val hasWeight = "model.q4.mglm" in present || "model.int8.mglm" in present
        require("manifest.json" in present && "vocab.txt" in present && hasWeight) {
            "Incomplete text reranker model package"
        }
        val json = JSONObject(directory.resolve("manifest.json").readText(Charsets.UTF_8))
        val version = json.optInt("version", 0)
        val arch = json.optString("architecture", "")
        val quant = json.optString("quantization", "")
        val modelId = json.optString("modelId", "").trim()
        val name = json.optString("name", "").trim()
        val validV1 = version == 1 && arch == "gpt2-causal-int8" && quant == "int8" && "model.int8.mglm" in present
        val validV2 = version == 2 && arch in setOf("tianshu-qwen3-distil-q4", "gpt2-causal-q4") && quant == "q4_0" && "model.q4.mglm" in present
        require((validV1 || validV2) && modelId.isNotEmpty() && name.isNotEmpty()) {
            "Unsupported text reranker manifest"
        }
        return Manifest(modelId, name, arch)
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
                        require(topFolder == folder) { "Multiple top-level folders in ZIP" }
                        parts[1]
                    }
                    else -> throw IllegalArgumentException("Unsupported nested ZIP path")
                }
                val limit = allowed[fileName]
                require(limit != null && names.add(fileName)) { "Unsupported or duplicate ZIP entry: $fileName" }
                var size = 0L
                staging.resolve(fileName).outputStream().buffered().use { output ->
                    while (true) {
                        val count = zip.read(buffer)
                        if (count < 0) break
                        size += count
                        total += count
                        require(size <= limit && total <= MAX_ARCHIVE) { "Text reranker archive exceeds size limit" }
                        output.write(buffer, 0, count)
                    }
                }
                require(size > 0) { "Empty model entry: $fileName" }
                zip.closeEntry()
            }
        }
    }

    companion object {
        private val lock = Any()
        private val transactions = Any()
        private val idPattern = Regex("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
        private const val MAX_ARCHIVE = 128L * 1024 * 1024
        private val allowed = mapOf(
            "manifest.json" to 64L * 1024,
            "vocab.txt" to 4L * 1024 * 1024,
            "model.int8.mglm" to MAX_ARCHIVE,
            "model.q4.mglm" to MAX_ARCHIVE,
        )

        fun defaultValidate(directory: File) {
            val handle = MigalaNative.openReranker(directory.absolutePath)
            try {
                MigalaNative.selfTestReranker(handle)
            } finally {
                MigalaNative.destroyReranker(handle)
            }
        }
    }
}

/** Process-wide SAF operations for local text reranker models. */
internal class TextRerankerOperations private constructor(
    val models: TextRerankerModels,
    private val post: (() -> Unit) -> Unit = { Handler(Looper.getMainLooper()).post(it) },
) {
    data class Outcome(val message: String?)

    private val worker = Executors.newSingleThreadExecutor { Thread(it, "Migala text model manager") }
    private val listeners = mutableSetOf<() -> Unit>()
    private val modelChangeListeners = mutableSetOf<() -> Unit>()
    var busy = false
        private set
    var outcome: Outcome? = null
        private set

    fun observe(listener: () -> Unit) { listeners.add(listener); listener() }
    fun removeObserver(listener: () -> Unit) { listeners.remove(listener) }
    fun observeModelChanges(listener: () -> Unit) { modelChangeListeners.add(listener) }
    fun removeModelChangeObserver(listener: () -> Unit) { modelChangeListeners.remove(listener) }

    fun recover() {
        submit(null, "文字重排模型恢复稍后可重试") { }
    }

    fun removeActive(): Boolean = submit("已移除文字重排模型并释放空间", "移除模型失败") {
        it.removeActive()
    }

    fun importFrom(context: Context, uri: Uri): Boolean = submit(
        context.getString(R.string.text_reranker_import_success),
        context.getString(R.string.text_reranker_import_failed),
    ) { store ->
        checkNotNull(context.contentResolver.openInputStream(uri)).use { input ->
            store.importArchive(input)
        }
    }

    private fun submit(success: String?, error: String, operation: (TextRerankerModels) -> Unit): Boolean {
        if (busy) return false
        busy = true
        outcome = null
        notifyObservers()
        worker.execute {
            val previous = models.active()?.id
            val completed = try {
                models.recover()
                operation(models)
                true
            } catch (_: Exception) {
                false
            } catch (_: LinkageError) {
                false
            }
            val changed = previous != models.active()?.id
            post {
                busy = false
                outcome = Outcome(if (completed) success else error)
                if (changed) modelChangeListeners.toList().forEach { it() }
                notifyObservers()
            }
        }
        return true
    }

    private fun notifyObservers() = listeners.toList().forEach { it() }

    companion object {
        private var instance: TextRerankerOperations? = null
        fun get(context: Context): TextRerankerOperations = instance ?: TextRerankerOperations(
            TextRerankerModels(context.applicationContext.textRerankerRoot()),
        ).also { instance = it }
    }
}
