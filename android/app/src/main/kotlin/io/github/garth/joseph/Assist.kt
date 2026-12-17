package io.github.garth.joseph

/**
 * Joseph as the phone's digital assistant (issue #52).
 *
 * When the user has chosen Joseph under Settings, Apps, Default apps,
 * Digital assistant app, holding the power button (or the gesture the phone
 * gives the assistant) sends the activity an assist intent. The app then
 * tells the page `assist`, and the page starts a dictation in Joseph's
 * conversation (assets/js/assist.js). The page may not have loaded yet, or
 * may be on the login page, so the request waits and goes again after each
 * hello until the page says it has taken it, or until [WAIT_MS] has passed:
 * a request that old was not meant for whatever the page shows by then.
 *
 * Over the lock screen the conversation is never shown. The app covers it
 * with a screen of its own, which says how the dictation stands from the
 * page's `assist-state` messages ([cover]) and offers what can be done.
 *
 * Android tells an app nothing of the power button being let go (it keeps
 * the key to itself), so the dictation ends on a pause or a tap, which the
 * page decides.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
class Assist(private val clock: () -> Long = System::currentTimeMillis) {
    private var since: Long? = null

    /** The words of the dictation that is waiting to be sent, for the cover. */
    var words: String? = null
        private set

    /** The gesture came. */
    fun requested() {
        since = clock()
        words = null
    }

    /** Whether a request waits for the page. One too old is dropped. */
    fun waiting(): Boolean {
        val at = since ?: return false
        if (clock() - at <= WAIT_MS) return true
        since = null
        return false
    }

    /** The page has taken the request. */
    fun taken() {
        since = null
    }

    /** What the cover shows for the page's `assist-state`, which also keeps the words for it. */
    fun cover(state: String, text: String?): Cover {
        if (state == "sending" && !text.isNullOrBlank()) words = text
        val cover = coverOf(state)
        if (!cover.words) words = null
        return cover
    }

    /** What the cover over the lock screen shows: a title, whether to show the words, and its buttons. */
    enum class Cover(val words: Boolean, val buttons: List<Button>) {
        LISTENING(false, listOf(Button.STOP)),
        WRITING(false, emptyList()),
        UNLOCK_TO_SEND(true, listOf(Button.DISCARD, Button.UNLOCK)),
        NOT_SENT(true, listOf(Button.DISCARD, Button.UNLOCK)),
        DRAFT(false, listOf(Button.DONE, Button.UNLOCK)),
        NOTHING(false, listOf(Button.DONE)),
        FAILED(false, listOf(Button.DONE)),

        /** Nothing more to show: the app goes back to the lock screen. */
        CLOSE(false, emptyList()),
    }

    enum class Button {
        /** Stop listening, and write down what was said. */
        STOP,

        /** Ask Android to unlock: then the words are sent. */
        UNLOCK,

        /** Throw the words away and go back to the lock screen. */
        DISCARD,

        /** Go back to the lock screen. */
        DONE,
    }

    companion object {
        /** How long a request waits for the page, in milliseconds. */
        const val WAIT_MS = 15_000L

        /** The intents that mean the assistant gesture. */
        val ACTIONS = setOf("android.intent.action.ASSIST", "android.intent.action.VOICE_COMMAND")

        fun coverOf(state: String): Cover = when (state) {
            "listening" -> Cover.LISTENING
            "transcribing" -> Cover.WRITING
            "sending" -> Cover.UNLOCK_TO_SEND
            "kept" -> Cover.NOT_SENT
            "draft" -> Cover.DRAFT
            "nothing" -> Cover.NOTHING
            "error" -> Cover.FAILED
            // "sent" comes only once the phone is unlocked, and "idle" when
            // the words were thrown away or the dictation was cancelled.
            else -> Cover.CLOSE
        }
    }
}
