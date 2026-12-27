package io.github.garth.joseph

/**
 * When read-aloud (Speech and Player) may read while the phone is locked: only the
 * reply to the assistant gesture the user has just sent. Anything else
 * that comes while the phone is locked is not read, and a reading going
 * on when the phone locks stops, so that nothing of the conversation is
 * spoken to whoever is near a locked phone.
 *
 * The exception is the first reading to start within [REPLY_MS] of the
 * page saying the gesture's words were sent (assist.js's "sent"), which
 * comes only after an unlock or with the phone already open. It may start
 * while the phone is locked and goes on if the phone locks.
 *
 * A quick answer to a question asked over the lock screen is read there
 * too ([answer]). It holds nothing of the conversation, and it stops when
 * the screen goes off.
 *
 * Nothing here needs Android, so it is tested on its own. The clock must be
 * one that nobody can set and that goes on while the phone sleeps
 * (SystemClock.elapsedRealtime), or the time could last longer.
 */
class LockedReading(private val clock: () -> Long) {
    private var sentAt: Long? = null

    /** Whether the page said it would read the reply to those words. */
    private var aloud = false

    /** Whether the reading going on now is the reply to the gesture. */
    private var reply = false

    /** The page sent the words of an assistant gesture. `aloud` is whether it will read the reply. */
    fun assistSent(aloud: Boolean = false) {
        sentAt = clock()
        this.aloud = aloud
    }

    /**
     * How much longer the reply to the gesture may still come and be read,
     * in milliseconds: 0 when none is due or the page will not read it.
     */
    fun dueFor(): Long {
        val at = sentAt ?: return 0
        return if (aloud) (at + REPLY_MS - clock()).coerceIn(0, REPLY_MS) else 0
    }

    /** The user does not want the reply read that is still due. With the phone locked, nothing is then. */
    fun replyUnwanted() {
        sentAt = null
    }

    /** Whether a reading may start, with the phone locked or not. The first one after a send uses it up. */
    fun mayStart(locked: Boolean): Boolean {
        val at = sentAt
        sentAt = null
        reply = at != null && clock() - at <= REPLY_MS
        return !locked || reply
    }

    /** A quick answer starts being read over the lock screen. It is no reply of Joseph's, so it stops at the lock. */
    fun answer() {
        reply = false
    }

    /** Whether the reading going on must stop now the phone has locked. */
    fun stopOnLock(): Boolean = !reply

    companion object {
        /** How long after a send its reply may still be read over the lock screen. */
        const val REPLY_MS = 120_000L
    }
}
