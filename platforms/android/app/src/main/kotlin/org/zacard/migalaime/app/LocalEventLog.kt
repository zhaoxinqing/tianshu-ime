package org.zacard.migalaime.app

/** Process-local diagnostics. Neither editor contents nor exception messages enter the ring. */
internal object LocalEventLog {
    enum class Event { Read, Write, Backspace, Completion, Decode, Learn, Rerank }
    private enum class Failure { State, Argument, Security, Linkage, Other }
    private const val CAPACITY = 128
    private val events = ArrayDeque<String>(CAPACITY)

    @Synchronized fun record(event: Event, error: Throwable) {
        val category = when (error) {
            is IllegalStateException -> Failure.State
            is IllegalArgumentException -> Failure.Argument
            is SecurityException -> Failure.Security
            is LinkageError -> Failure.Linkage
            else -> Failure.Other
        }
        if (events.size == CAPACITY) events.removeFirst()
        events.addLast("$event:$category")
    }

    @Synchronized fun snapshot(): List<String> = events.toList()
}
