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
 * The page is told with `assist` whether the gesture came over a lock
 * screen that asks the user to authenticate ([UnlockProof.locked]). If it did, and the server answers quick questions, the page asks
 * the server about the words before it asks for an unlock: the cover says
 * so ([Cover.ASKING]), and then shows the answer ([Cover.ANSWER]), which
 * is read aloud if the page says to: in the phone's own voice ([reads]), or
 * in the server's, which the page then sends ([plays]). Nothing of the conversation
 * is in such an answer, and the words go to Joseph only if the user then
 * unlocks for it.
 *
 * Android tells an app nothing of the power button being let go (it keeps
 * the key to itself), so the dictation ends on a pause or a tap, which the
 * page decides.
 *
 * The activity is exported, so any app could send it an assist intent by
 * name and start a dictation, over the lock screen too. Only one the
 * system sent counts ([trusted]): Joseph must hold the assistant role, and
 * the app that started the activity (its referrer, with the intent's own
 * referrer extras ignored) must be SystemUI, installed as part of the
 * system. Being part of the system is not enough: the shell is too, so
 * `adb shell am start -a android.intent.action.ASSIST` would count. Recents
 * starting the app again with the intent it was first given is not a
 * gesture either ([gesture]).
 *
 * The phone buzzes once when the gesture's dictation starts listening
 * ([buzz]), since nothing else says so over the lock screen.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
class Assist(private val clock: () -> Long = System::currentTimeMillis) {
    private var since: Long? = null

    /** When the gesture came, until the page says how its dictation stands. */
    private var unansweredSince: Long? = null

    /** The words of the dictation that is waiting to be sent, for the cover. */
    var words: String? = null
        private set

    /** Whether the gesture's buzz is still to come. */
    private var buzzOwed = false

    /** Whether the gesture's quick answer may still be read aloud. */
    private var answerOwed = false

    /** Whether the page may send the quick answer's speech to be played. */
    private var playOwed = false

    /** The gesture came. */
    fun requested() {
        since = clock()
        unansweredSince = since
        words = null
        buzzOwed = true
        answerOwed = true
        playOwed = false
    }

    /**
     * Whether to read a quick answer aloud, in the phone's own voice, for
     * the page's `assist-state`: one answer a gesture, and only when the
     * page says to (read-aloud is on). Any page of the server's origin can
     * send the state, so without a gesture nothing is read, and a second
     * answer is not. With `play` the page is to send the answer in the
     * server's voice instead, which [plays] then allows.
     */
    fun reads(state: String, speak: Boolean, text: String?, play: Boolean = false): Boolean {
        if (state != "answer" || !answerOwed) return false
        answerOwed = false
        if (text.isNullOrBlank()) return false
        playOwed = play && !speak
        return speak
    }

    /** Whether the page may play the quick answer now: once, after the gesture's answer was shown. */
    fun plays(): Boolean = playOwed.also { playOwed = false }

    /** The user is done with the quick answer, so speech that comes for it later is not played. */
    fun answerOver() {
        playOwed = false
    }

    /**
     * Whether to buzz for the page's `assist-state`: once a gesture, when
     * its dictation starts listening. Any page of the server's origin can
     * send the state, so without a gesture nothing buzzes.
     */
    fun buzz(state: String): Boolean {
        if (state != "listening" || !buzzOwed) return false
        buzzOwed = false
        return true
    }

    /**
     * Whether the page has said nothing of the dictation for [WAIT_MS]
     * since the gesture: it has not loaded, or cannot reach the server.
     */
    fun unanswered(): Boolean {
        val at = unansweredSince ?: return false
        return clock() - at > WAIT_MS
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
        unansweredSince = null
        if (state in WITH_WORDS && !text.isNullOrBlank()) words = text
        val cover = coverOf(state)
        if (!cover.words) words = null
        return cover
    }

    /** What the cover over the lock screen shows: a title, whether to show the words, and its buttons. */
    enum class Cover(val words: Boolean, val buttons: List<Button>) {
        /** The gesture came and the page has not started listening yet. */
        STARTING(false, listOf(Button.DONE)),
        LISTENING(false, listOf(Button.STOP)),
        WRITING(false, emptyList()),
        UNLOCK_TO_SEND(true, listOf(Button.DISCARD, Button.UNLOCK)),
        NOT_SENT(true, listOf(Button.DISCARD, Button.UNLOCK)),
        DRAFT(false, listOf(Button.DONE, Button.UNLOCK)),
        NOTHING(false, listOf(Button.DONE)),
        FAILED(false, listOf(Button.DONE)),

        /** The page wants a login first, which is done unlocked. */
        LOGIN(false, listOf(Button.DONE, Button.UNLOCK)),

        /** The dictation ran to its longest, and its words were kept unsent. */
        LONG(false, listOf(Button.DONE, Button.UNLOCK)),

        /**
         * The words were heard faintly, or are a phrase Whisper makes up
         * from noise, so they were kept unsent for the user to check.
         */
        UNSURE(true, listOf(Button.DISCARD, Button.UNLOCK)),

        /** The server is asked whether it can answer the words with the phone locked. */
        ASKING(true, listOf(Button.DISCARD, Button.UNLOCK)),

        /**
         * A quick answer, which is shown in place of the words. Nothing
         * was sent to Joseph: unlocking sends the words, and the other
         * button throws them away.
         */
        ANSWER(false, listOf(Button.DISCARD, Button.UNLOCK)),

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

        /** The states whose text is the words that wait to be sent. */
        private val WITH_WORDS = setOf("sending", "unsure", "asking")

        /** The id a quick answer is read aloud under. It is none of the page's, so the page ignores what it hears of it. */
        const val ANSWER_ID = "quick-answer"

        /** The intent that means the assistant gesture. */
        const val ACTION = "android.intent.action.ASSIST"

        /** Intent.ACTION_VOICE_COMMAND, which some headsets and older phones send for the assistant. */
        const val VOICE_COMMAND = "android.intent.action.VOICE_COMMAND"

        /**
         * The apps that send the gesture. In AOSP, holding the power button
         * (PhoneWindowManager.launchAssistAction), the assistant's corner
         * swipe and the navigation bar's long press all go through
         * StatusBarManagerInternal.startAssist to SystemUI's AssistManager,
         * whose startAssistActivity starts the assistant's activity itself
         * (frameworks/base, PhoneWindowManager.java, SearchManagerService.java
         * and packages/SystemUI/.../assist/AssistManager.java). The Pixel's
         * log says `from com.android.systemui` for the power button.
         */
        val GESTURE_SENDERS = setOf("com.android.systemui")

        /** Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY: Recents started the app with its old intent. */
        const val LAUNCHED_FROM_HISTORY = 0x00100000

        /** Whether an intent with this action and these flags is the gesture. */
        fun gesture(action: String?, flags: Int): Boolean =
            action == ACTION && flags and LAUNCHED_FROM_HISTORY == 0

        /** The package of the app that started the activity, from its referrer (android-app://package). */
        fun launcherOf(referrer: String?): String? {
            val rest = referrer?.removePrefix("android-app://")?.takeIf { it != referrer } ?: return null
            return rest.substringBefore('/').takeIf { it.isNotEmpty() }
        }

        /**
         * Whether a gesture is the system's: Joseph is the assistant, and
         * SystemUI sent it, as an app of the system image (a package of that
         * name installed some other way is not).
         */
        fun trusted(roleHeld: Boolean, launcher: String?, launcherIsSystem: Boolean): Boolean =
            roleHeld && launcher in GESTURE_SENDERS && launcherIsSystem

        /** Whether an intent asks for the assistant, so that the app logs it whether it is taken or not. */
        fun asksForAssistant(action: String?): Boolean = action == ACTION || action == VOICE_COMMAND

        /** The page's `text`, with JSON's null and an empty string as none. */
        fun textOf(message: org.json.JSONObject): String? =
            if (message.isNull("text")) null else message.optString("text").ifEmpty { null }

        /**
         * Whether an answer is not read though the user has read-aloud on:
         * the page then gives the reason as `silent`. In an app that can
         * play the server's voice the only one is that there is no voice.
         */
        fun silent(state: String, message: org.json.JSONObject): Boolean =
            state == "answer" && !message.isNull("silent")

        fun coverOf(state: String): Cover = when (state) {
            "listening" -> Cover.LISTENING
            "transcribing" -> Cover.WRITING
            "sending" -> Cover.UNLOCK_TO_SEND
            "kept" -> Cover.NOT_SENT
            "draft" -> Cover.DRAFT
            "nothing" -> Cover.NOTHING
            "error" -> Cover.FAILED
            "login" -> Cover.LOGIN
            "long" -> Cover.LONG
            "unsure" -> Cover.UNSURE
            "asking" -> Cover.ASKING
            "answer" -> Cover.ANSWER
            // "sent" comes only once the phone is unlocked, and "idle" when
            // the words were thrown away or the dictation was cancelled.
            else -> Cover.CLOSE
        }
    }
}
