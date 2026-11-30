package org.zacard.migalaime.spi

class MigalaNative private constructor(private var handle: Long) : AutoCloseable {
    companion object { init { runCatching { System.loadLibrary("migala_ffi") } }; @JvmStatic external fun create(schemeJson: String): Long }
    private external fun keyNative(handle: Long, key: Int): Int
    private external fun destroy(handle: Long)
    fun key(key: Char): Int = keyNative(handle, key.code)
    override fun close() { if (handle != 0L) { destroy(handle); handle = 0L } }
}
