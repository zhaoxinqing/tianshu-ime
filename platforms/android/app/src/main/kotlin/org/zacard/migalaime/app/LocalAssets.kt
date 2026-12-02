package org.zacard.migalaime.app

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import org.zacard.migalaime.spi.MigalaNative
import org.zacard.migalaime.spi.SchemeKeyHints
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.concurrent.Executors

internal class LocalAssetStore(private val context: Context) {
    private val custom get() = context.filesDir.resolve("custom-scheme.json")
    private val dictionary get() = context.filesDir.resolve(UserDictionaryFile)

    data class Scheme(val json: String, val name: String, val hints: SchemeKeyHints?, val usingFallback: Boolean = false)

    fun scheme(): Scheme {
        try {
            if (custom.isFile) {
                return parseScheme(custom.inputStream().use { readText(it, MaxSchemeBytes) })
            }
        } catch (_: Exception) {
            // If storage was damaged, retain the file and use the packaged scheme.
        }
        val json = context.assets.open("migala3.json").use { readText(it, MaxSchemeBytes) }
        return Scheme(json, "米旮旯3（默认）", null, usingFallback = custom.exists())
    }

    fun installScheme(source: InputStream) {
        val scheme = parseScheme(source.use { readText(it, MaxSchemeBytes) })
        val staged = File.createTempFile("migala-scheme-", ".tmp", context.filesDir)
        try {
            staged.outputStream().use {
                it.write(scheme.json.toByteArray(Charsets.UTF_8))
                it.fd.sync()
            }
            Files.move(staged.toPath(), custom.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally {
            staged.delete()
        }
    }

    fun useDefaultScheme() { Files.deleteIfExists(custom.toPath()) }

    fun restoreDictionary(source: InputStream) {
        val text = source.use { readText(it, MaxBackupBytes) }
        verifyDictionaryChecksum(text)
        MigalaNative.restoreUserDict(dictionary.absolutePath, text)
    }

    private fun verifyDictionaryChecksum(text: String) {
        val lineStart = text.indexOf('\n') + 1
        val lineEnd = text.indexOf('\n', lineStart)
        var found = false
        text.lineSequence().forEachIndexed { index, line ->
            val comment = line.trimStart()
            if (!comment.startsWith('#') || !comment.drop(1).trimStart().startsWith(ChecksumName, ignoreCase = true)) {
                return@forEachIndexed
            }
            require(index == 1 && !found && lineEnd >= 0) { "Checksum declaration must appear only on line two" }
            found = true
        }
        if (found) {
            val payload = text.removeRange(lineStart, lineEnd + 1)
            require(text.substring(lineStart, lineEnd) == ChecksumComment + digest(payload)) {
                "Invalid checksum declaration or dictionary checksum mismatch"
            }
        }
    }

    fun backupDictionary(): ByteArray {
        val tsv = MigalaNative.backupUserDict(dictionary.absolutePath)
        val endOfHeader = tsv.indexOf('\n') + 1
        return (tsv.substring(0, endOfHeader) + ChecksumComment + digest(tsv) + "\n" + tsv.substring(endOfHeader))
            .toByteArray(Charsets.UTF_8).also { check(it.size <= MaxBackupBytes) }
    }

    private fun parseScheme(json: String): Scheme {
        require(MigalaNative.validateScheme(json))
        val parsed = JSONObject(json)
        val initials = parsed.getJSONObject("initials")
        val finals = parsed.getJSONObject("finals")
        val legacyFinals = finals.remove("0") as? JSONArray
        val effectiveJson = if (legacyFinals != null) {
            val eighth = finals.optJSONArray("8") ?: JSONArray().also { finals.put("8", it) }
            for (index in 0 until legacyFinals.length()) eighth.put(legacyFinals.getString(index))
            (parsed.toString(2) + "\n").also { require(MigalaNative.validateScheme(it)) }
        } else json
        val zero = parsed.getString("zeroInitialKey")
        fun row(table: JSONObject, key: String): List<String> = table.optJSONArray(key)?.let { values ->
            List(values.length()) { values.getString(it) }
        }.orEmpty()
        val hints = List(10) { digit ->
            val key = digit.toString()
            val leading = row(initials, key).let { if (key == zero) listOf("零") + it else it }
            val finalsDisplay = row(finals, key).map {
                when (it) {
                    "v" -> "ü"
                    "ve", "ue" -> "üe"
                    else -> it
                }
            }.distinct()
            SchemeKeyHints.Row(leading.joinToString(" "), finalsDisplay.joinToString(" "))
        }
        return Scheme(effectiveJson, parsed.getString("displayName"), SchemeKeyHints(hints))
    }

    private fun readText(source: InputStream, limit: Int): String {
        val output = ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        while (true) {
            val count = source.read(buffer)
            if (count < 0) break
            check(count in 1..limit - output.size()) { "Document is too large or unreadable" }
            output.write(buffer, 0, count)
        }
        return Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(output.toByteArray())).toString().removePrefix("\uFEFF")
    }

    private fun digest(value: String): String = MessageDigest.getInstance("SHA-256")
        .digest(value.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

    companion object {
        const val UserDictionaryFile = "user_dict.sqlite3"
        private const val MaxSchemeBytes = 64 * 1024
        private const val MaxBackupBytes = 16 * 1024 * 1024
        private const val ChecksumName = "migala-sha256"
        private const val ChecksumComment = "# $ChecksumName "
    }
}

/** One SAF operation at a time across settings activities. UI callbacks run on the main thread. */
internal class LocalAssetOperations private constructor(private val context: Context) {
    enum class Action(val request: Int, val mime: String, val filename: String? = null) {
        ImportScheme(10, "*/*"), ExportScheme(11, "application/json", "migala3.json"),
        ImportDictionary(12, "*/*"), ExportDictionary(13, "text/tab-separated-values", "backup.migala-userdict.tsv"),
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "Migala local assets") }
    private val store = LocalAssetStore(context)
    private val listeners = mutableSetOf<() -> Unit>()
    private val dictionaryListeners = mutableSetOf<() -> Unit>()
    private var pendingPicker: Action? = null
    var busy = false
        private set
    var message: String? = null
        private set
    var schemeName: String? = null
        private set
    var schemeRevision = 0L
        private set

    fun observe(listener: () -> Unit) { listeners.add(listener); listener() }
    fun removeObserver(listener: () -> Unit) { listeners.remove(listener) }
    fun observeDictionary(listener: () -> Unit) { dictionaryListeners.add(listener) }
    fun removeDictionaryObserver(listener: () -> Unit) { dictionaryListeners.remove(listener) }

    fun loadStatus() {
        if (schemeName == null) submit(null, "无法读取键位状态") { }
    }

    fun resetScheme() = submit("已恢复默认键位，下次打开键盘时生效", "恢复失败，请重试", schemeChanged = true) {
        store.useDefaultScheme()
    }

    fun beginPicker(action: Action): Boolean {
        if (busy || pendingPicker != null) return false
        pendingPicker = action
        return true
    }

    fun completePicker(action: Action, uri: Uri?): Boolean {
        if (pendingPicker != null && pendingPicker != action) return false
        pendingPicker = null
        return uri == null || run(action, uri)
    }

    fun clearStalePicker() {
        pendingPicker = null
    }

    private fun run(action: Action, uri: Uri) = when (action) {
        Action.ImportScheme -> submit("键位已导入，下次打开键盘时生效", "导入失败，请检查 UTF-8 键位 JSON", schemeChanged = true) {
            read(uri, store::installScheme)
        }
        Action.ExportScheme -> submit("键位已导出", "导出失败，请重新选择文件") {
            write(uri, store.scheme().json.toByteArray(Charsets.UTF_8))
        }
        Action.ImportDictionary -> submit("词库已合并，本机已有词条已保留", "恢复失败，请检查词库格式或完整性", dictionaryChanged = true) {
            read(uri, store::restoreDictionary)
        }
        Action.ExportDictionary -> submit("词库已备份", "备份失败，请重新选择文件") {
            write(uri, store.backupDictionary())
        }
    }

    private fun read(uri: Uri, read: (InputStream) -> Unit) {
        read(checkNotNull(context.contentResolver.openInputStream(uri)))
    }

    private fun write(uri: Uri, bytes: ByteArray) {
        checkNotNull(context.contentResolver.openOutputStream(uri, "wt")).use { it.write(bytes) }
    }

    private fun submit(success: String?, error: String, schemeChanged: Boolean = false,
                       dictionaryChanged: Boolean = false, operation: () -> Unit): Boolean {
        if (busy || pendingPicker != null) return false
        busy = true
        message = null
        notifyObservers()
        worker.execute {
            val completed = try {
                operation()
                true
            } catch (_: Exception) {
                false
            } catch (_: LinkageError) {
                false
            }
            val name = try {
                val scheme = store.scheme()
                if (scheme.usingFallback) "${scheme.name} · 自定义文件损坏" else scheme.name
            } catch (_: Exception) {
                null
            } catch (_: LinkageError) {
                null
            }
            main.post {
                if (completed && schemeChanged) schemeRevision++
                if (completed && dictionaryChanged) dictionaryListeners.toList().forEach { it() }
                schemeName = name ?: schemeName
                message = if (completed) success else error
                busy = false
                notifyObservers()
            }
        }
        return true
    }

    private fun notifyObservers() = listeners.toList().forEach { it() }

    companion object {
        private var instance: LocalAssetOperations? = null
        fun get(context: Context) = instance ?: LocalAssetOperations(context.applicationContext).also { instance = it }
    }
}
