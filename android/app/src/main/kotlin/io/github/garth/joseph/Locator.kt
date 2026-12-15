package io.github.garth.joseph

/**
 * Answers the server's requests for where the phone is
 * (`Joseph.Phone.Location` on the server), and holds the rules for it.
 * Nothing here needs Android: [Where] is the phone it asks, and the
 * service gives it each request with the connection it came on.
 *
 * The rules:
 *
 *  - Nothing is given while anything stands in the way: the user's
 *    switch, Android's permissions, or notifications the app may not
 *    show. That is looked at when the request comes and again when the
 *    fix has been found, so a switch turned off in between is obeyed.
 *  - The user is shown that the location was read before it is sent, and
 *    if that cannot be shown it is not sent.
 *  - The phone gives its location only so often ([Reads]).
 *  - Android is asked for one fix at a time. A request that comes while
 *    one is being found waits for it, and each request is answered on the
 *    connection it came on, so one that came on a new connection is
 *    answered there and one whose connection has gone is dropped. If
 *    nobody is left to answer, nothing was read and nothing is shown.
 *  - Turned off, the search under way is stopped and whoever waits is
 *    told "off".
 *
 * All of it runs on one thread, the service's main one.
 */
class Locator(private val phone: Phone, private val store: Store, private val now: () -> Long) {
    /** The phone the locator asks. */
    interface Phone {
        /** What stands in the way of a fix now, in the server's word for it, or null. */
        fun problem(): String?

        /**
         * Looks for where the phone is and calls [then] once, with null
         * when no fix came. Answers how to stop looking, after which
         * [then] is not to be acted on.
         */
        fun find(then: (Fix?) -> Unit): () -> Unit

        /**
         * Shows the user that Joseph has read the location, for the
         * [count]th time in an hour. Answers false when it could not be
         * shown.
         */
        fun say(count: Int): Boolean
    }

    /** Where the times of the reads are kept ([Reads]). */
    interface Store {
        var reads: String?
    }

    /** The connection a request came on. */
    interface Asker {
        /** Whether it is still the connection in use. */
        fun live(): Boolean

        fun send(text: String)
    }

    data class Fix(
        val latitude: Double,
        val longitude: Double,
        val accuracy: Float?,
        val time: Long,
        val provider: String?,
    )

    private class Waiting(val id: String, val asker: Asker)

    private val waiting = mutableListOf<Waiting>()

    /** The number of the search under way, so that one that was stopped is not acted on. */
    private var search = 0
    private var searching = false
    private var stop: (() -> Unit)? = null

    /** The server asks, in the request numbered [id], on the connection [asker]. */
    fun ask(id: String, asker: Asker) {
        val problem = phone.problem() ?: TOO_OFTEN.takeUnless { Reads(store.reads).allows(now()) }
        if (problem != null) {
            refuse(listOf(Waiting(id, asker)), problem)
            return
        }
        if (waiting.size >= MOST_WAITING) {
            refuse(listOf(Waiting(id, asker)), TOO_OFTEN)
            return
        }
        waiting += Waiting(id, asker)
        if (searching) return

        val number = ++search
        searching = true
        val stopping = phone.find { fix -> found(number, fix) }
        // A phone that answered at once has no search left to stop.
        if (searching && search == number) stop = stopping
    }

    private fun found(number: Int, fix: Fix?) {
        if (!searching || number != search) return
        searching = false
        stop = null
        val asked = waiting.filter { it.asker.live() }
        waiting.clear()
        // Nobody is left to give it to, so nothing was read.
        if (asked.isEmpty()) return

        if (fix == null) {
            refuse(asked, TIMEOUT)
            return
        }
        // The switch may have gone off while Android looked.
        val problem = phone.problem()
        if (problem != null) {
            refuse(asked, problem)
            return
        }
        val reads = Reads(store.reads)
        val count = reads.add(now())
        // Shown before it is sent, and not sent when it cannot be shown.
        if (!phone.say(count)) {
            refuse(asked, NOTIFICATIONS)
            return
        }
        store.reads = reads.toString()
        for (request in asked) {
            request.asker.send(
                Protocol.location(request.id, fix.latitude, fix.longitude, fix.accuracy, fix.time, fix.provider)
            )
        }
    }

    /** The user turned the switch off: the search stops and whoever waits is told. */
    fun off() {
        val asked = waiting.toList()
        halt()
        refuse(asked, OFF)
    }

    /** The service is going: the search stops and nobody is answered. */
    fun stop() = halt()

    private fun halt() {
        search++
        searching = false
        waiting.clear()
        stop?.invoke()
        stop = null
    }

    private fun refuse(asked: List<Waiting>, problem: String) {
        for (request in asked) {
            if (request.asker.live()) request.asker.send(Protocol.noLocation(request.id, problem))
        }
    }

    companion object {
        const val OFF = "off"
        const val TIMEOUT = "timeout"
        const val NOTIFICATIONS = "notifications"
        const val TOO_OFTEN = "too_often"

        /** The most requests that wait for one fix. */
        const val MOST_WAITING = 8
    }
}
