package io.github.garth.joseph

/**
 * When the app runs its media playback service (ReadingService), without
 * which Android 17 mutes what it plays once no part of it can be seen: the
 * screen is off, or another app is in front. The service runs while a reply
 * is being read, in either voice, and is gone when that ends.
 *
 * Only a service started while the app can be seen has the full right to
 * play: Android refuses one started later, and one started as the screen
 * goes off may still be muted. So it starts with the reading. The reply to
 * the assistant gesture may be read with the phone locked (LockedReading)
 * and may come once the screen is off, so for that one the service starts
 * when the words are sent, and waits until the reply is read or is no
 * longer due.
 *
 * A service started as a foreground one must reach the foreground before it
 * is stopped, or Android ends the app. One that is no longer wanted while
 * it starts is therefore stopped once it has.
 *
 * It belongs to one activity at a time, the last to [open] it. When Android
 * replaces the activity, the new one is created before the old one is
 * destroyed, so the new one ends what the old one had the service for, and
 * the old one can no longer change it.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
class ReadingHold(private val service: Service) {
    /** What the service runs for. */
    enum class For { READING, REPLY }

    interface Service {
        /** Starts the service, which calls [began]. Answers whether Android let it. */
        fun start(): Boolean

        /** Says what the running service is there for now. */
        fun show(what: For)

        fun stop()
    }

    private enum class State { OFF, STARTING, ON }

    private var state = State.OFF

    /** What the service is wanted for now, or null. */
    var wanted: For? = null
        private set

    /** What ends the reading and the wait for one, which is also how the activity is known. */
    private var owner: (() -> Unit)? = null

    /** An activity has been created, and has nothing to read yet. */
    fun open(stopReading: () -> Unit) {
        owner = stopReading
        want(stopReading, null)
    }

    /** That activity is gone. */
    fun close(stopReading: () -> Unit) {
        want(stopReading, null)
        if (owner === stopReading) owner = null
    }

    /** The user wants nothing read any more. */
    fun stopReading() {
        owner?.invoke()
    }

    /** Starts, changes or stops the service, as what the activity wants it for has changed. */
    fun want(by: () -> Unit, what: For?) {
        if (by !== owner) return
        val was = wanted
        wanted = what
        when (state) {
            State.OFF -> if (what != null && service.start()) state = State.STARTING
            State.STARTING -> {}
            State.ON -> when (what) {
                null -> over()
                was -> {}
                else -> service.show(what)
            }
        }
    }

    /** The service has reached the foreground. */
    fun began() {
        state = State.ON
        if (wanted == null) over()
    }

    /** The service is gone, whoever stopped it. */
    fun ended() {
        state = State.OFF
    }

    private fun over() {
        state = State.OFF
        service.stop()
    }

    companion object {
        /**
         * How long the service outlasts a reading that came to its end, in
         * milliseconds. The page starts the next reply it has waiting in
         * that time, and out of sight Android would refuse that one a
         * service of its own.
         */
        const val NEXT_MS = 1_000L

        /** What the service is wanted for. `dueFor` is how long the gesture's reply is still due, in milliseconds. */
        fun what(reading: Boolean, dueFor: Long): For? = when {
            reading -> For.READING
            dueFor > 0 -> For.REPLY
            else -> null
        }
    }
}
