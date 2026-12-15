package io.github.garth.joseph

import java.util.concurrent.CopyOnWriteArraySet

/**
 * How the app's own connection to the server stands, for whoever in the
 * app wants to know: the service that holds it writes here, and the
 * activity reads it to tell the settings page.
 */
object Connection {
    enum class State(val word: String) {
        /** No service is running: the app is not enrolled, or was refused. */
        OFF("off"),

        /** A try is under way. */
        CONNECTING("connecting"),

        /** The server has taken the app's signature. */
        CONNECTED("connected"),

        /** The last try failed and the next is waited for. */
        WAITING("waiting"),
    }

    @Volatile
    var state: State = State.OFF
        private set

    /** When the connection was last lost, in milliseconds, or 0 when it has not been. */
    @Volatile
    var lostAt: Long = 0
        private set

    private val listeners = CopyOnWriteArraySet<() -> Unit>()

    fun set(next: State, now: Long = System.currentTimeMillis()) {
        if (next == state) return
        if (state == State.CONNECTED || (lostAt == 0L && next == State.WAITING)) lostAt = now
        if (next == State.CONNECTED || next == State.OFF) lostAt = 0
        state = next
        listeners.forEach { it() }
    }

    /** Has [listener] called after each change, on whichever thread made it. */
    fun listen(listener: () -> Unit) {
        listeners += listener
    }

    fun unlisten(listener: () -> Unit) {
        listeners -= listener
    }
}
