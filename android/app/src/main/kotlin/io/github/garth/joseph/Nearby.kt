package io.github.garth.joseph

import kotlin.math.round

/**
 * Answers the server when it asks about where the phone is for a weather
 * question (`Joseph.Phone.Location.nearby/2` on the server). The user has
 * just asked it aloud at the locked phone and named no place.
 *
 * The switch is the one for Joseph's own requests ([Where.allowed]), and
 * the rest differs from [Locator]:
 *
 *  - It answers only while the app is open over the lock screen for the
 *    assistant gesture ([Leave]), and [Leave.READS] times for each
 *    gesture. A server that asks at any other time is told nothing of
 *    use, so this cannot follow the phone.
 *  - No notification is shown. The user has asked for the weather a moment
 *    before and gets the answer on the screen they are looking at, and
 *    without the gesture there is no read to tell them of.
 *  - The place is rounded here to two decimal places, which is about a
 *    kilometre, and goes with the time it was found and nothing else.
 *  - A place Android already has is used when it is less than [RECENT_MS]
 *    old. Otherwise Android is given [WAIT_MS] to find one, since the
 *    user is waiting.
 *
 * What stands in the way is looked at when the request comes and again
 * before the answer goes. Nothing here needs Android, and all of it runs
 * on the service's main thread.
 */
class Nearby(private val phone: Phone, private val leave: Leave, private val now: () -> Long) {
    /** The phone that is asked. */
    interface Phone {
        /** What stands in the way of a place for the weather, in the server's word for it, or null. */
        fun barred(): String?

        /** The place Android has already, however old, or null. */
        fun last(): Place?

        /** Looks for the phone for at most [WAIT_MS], and calls [then] once. Answers how to stop. */
        fun look(then: (Place?) -> Unit): () -> Unit
    }

    /** A place, and how many milliseconds ago the phone was there. */
    data class Place(val latitude: Double, val longitude: Double, val age: Long)

    /**
     * Whether the app is open over the lock screen for the gesture. The
     * activity says so and the service asks, both on the main thread.
     * [clock] is a time that only goes forward.
     */
    class Leave(private val clock: () -> Long) {
        private var since: Long? = null
        private var reads = 0

        /** The gesture opened the app over the lock screen. */
        fun given() {
            since = clock()
            reads = 0
        }

        /** The phone was unlocked, or the app has gone. */
        fun over() {
            since = null
        }

        fun stands(): Boolean = since?.let { clock() - it in 0..LONGEST_MS } == true && reads < READS

        fun used() {
            reads++
        }

        companion object {
            /** Longer than a dictation and its answer take. */
            const val LONGEST_MS = 5 * 60_000L
            const val READS = 3
        }
    }

    private var search = 0
    private var stop: (() -> Unit)? = null
    private var waiting: Pair<String, Locator.Asker>? = null

    /** The server asks, in the request numbered [id], on the connection [asker]. */
    fun ask(id: String, asker: Locator.Asker) {
        val problem = problem()
        if (problem != null || waiting != null) {
            refuse(id, asker, problem ?: Locator.TOO_OFTEN)
            return
        }
        val last = phone.last()
        if (last != null && last.age in 0..RECENT_MS) {
            answer(id, asker, last)
            return
        }
        val number = ++search
        waiting = id to asker
        val stopping = phone.look { place ->
            if (number == search && waiting != null) {
                waiting = null
                stop = null
                if (place == null) refuse(id, asker, Locator.TIMEOUT) else answer(id, asker, place)
            }
        }
        if (waiting != null) stop = stopping
    }

    private fun problem(): String? = phone.barred() ?: UNASKED.takeUnless { leave.stands() }

    private fun answer(id: String, asker: Locator.Asker, place: Place) {
        // The switch may have gone off, or the user away, while Android looked.
        val problem = problem()
        if (problem != null) {
            refuse(id, asker, problem)
            return
        }
        if (!asker.live()) return
        leave.used()
        asker.send(Protocol.nearby(id, rough(place.latitude), rough(place.longitude), now() - place.age))
    }

    private fun refuse(id: String, asker: Locator.Asker, problem: String) {
        if (asker.live()) asker.send(Protocol.noLocation(id, problem))
    }

    /** The switch went off, or the service is going: the search stops, and whoever waits is told. */
    fun off() {
        val asked = waiting
        search++
        waiting = null
        stop?.invoke()
        stop = null
        if (asked != null) refuse(asked.first, asked.second, Locator.OFF)
    }

    companion object {
        /** The age at which a place Android has is too old for the weather. */
        const val RECENT_MS = 10 * 60_000L

        /** How long Android is given to find the phone. */
        const val WAIT_MS = 2_500L

        /** What is answered when nobody has just made the gesture. */
        const val UNASKED = "unavailable"

        /** To two decimal places, about a kilometre. */
        fun rough(degrees: Double): Double = round(degrees * 100) / 100
    }
}
