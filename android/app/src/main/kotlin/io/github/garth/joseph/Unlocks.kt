package io.github.garth.joseph

import android.content.Context
import android.content.Intent

/**
 * The unlocks the app asks Android for, so that the words of the assistant
 * gesture go only after an unlock that was asked for them.
 *
 * Android answers each request later, through a callback, and not always
 * with what the user meant: a request the user has backed out of, or one
 * from before the screen went off or before a new gesture, could still be
 * told of a success when the user next unlocks the phone for some other
 * reason. So each request has a number, only the newest one counts, and it
 * stops counting when it is given up ([over]). MainActivity tells the page
 * `unlocked` only when [succeeded] says so.
 *
 * Nothing here needs Android running, so it is tested on its own.
 */
class Unlocks {
    private var last = 0
    private var open: Int? = null

    /** Whether Android has been asked and has not answered: its prompt covers the app's screen and takes every touch. */
    val asking: Boolean
        get() = open != null

    /** Android is asked for an unlock. Answers the request's number. An earlier one counts no more. */
    fun ask(): Int {
        last += 1
        open = last
        return last
    }

    /** Whether this request is the one waited for. */
    fun waitsFor(request: Int): Boolean = open == request

    /** The request is given up: the screen went off, the app went out of sight, or a new gesture came. Answers whether there was one. */
    fun over(): Boolean {
        val was = asking
        open = null
        return was
    }

    /** Android says the phone was unlocked for this request: whether that still counts. */
    fun succeeded(request: Int): Boolean = settle(request)

    /** Android says this request was cancelled or failed: whether it was still the one waited for. */
    fun failed(request: Int): Boolean = settle(request)

    private fun settle(request: Int): Boolean {
        if (!waitsFor(request)) return false
        open = null
        return true
    }

    companion object {
        /** What Android broadcasts once the user has unlocked the phone, however they did it. */
        const val PRESENT = Intent.ACTION_USER_PRESENT

        /**
         * Who that is taken from. SystemUI sends it, which is an app like any
         * other to a receiver that is not exported, so that one never hears
         * it (seen on Android 17). Android lets only the system send it.
         */
        const val PRESENT_FROM = Context.RECEIVER_EXPORTED

        /** Whether a broadcast says so. One with no action gets past the receiver's filter, and any app may send that. */
        fun unlocked(action: String?): Boolean = action == PRESENT
    }
}
