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
 * page's `assist-state` messages ([cover]) and offers what can be done. It
 * shows the user's own words of this request too, while they are spoken
 * and afterwards, and never what else the message box holds.
 *
 * While Android's prompt to unlock is up it covers that screen and takes
 * every touch, so the screen has no buttons then ([buttons]). They come
 * back if the user backs out ([backedOut]). The unlock is not the user's
 * word that the request may go: the page counts down once the phone is
 * open, with a way to stop it.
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

    /** The words of the gesture's dictation, as heard so far or as they are to be sent, for the cover. */
    var words: String? = null
        private set

    /** Why the quick answer on the cover is not heard, for as long as the cover shows that answer. */
    private var silence: String? = null

    /** Whether the gesture's buzz is still to come. */
    private var buzzOwed = false

    /** Whether the gesture's quick answer may still be read aloud. */
    private var answerOwed = false

    /** Whether the page may send the quick answer's speech to be played. */
    private var playOwed = false

    /** Whether the gesture's words may still be sent, and their reply waited for. */
    private var sendOwed = false

    /** The gesture came. */
    fun requested() {
        since = clock()
        unansweredSince = since
        words = null
        silence = null
        buzzOwed = true
        answerOwed = true
        playOwed = false
        sendOwed = true
    }

    /**
     * Whether the page's "sent" is about a gesture the app saw: once for
     * each. Any page of the server's origin can send the state, and could
     * otherwise keep the app waiting for a reply for as long as it liked.
     */
    fun sends(): Boolean = sendOwed.also { sendOwed = false }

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

    /**
     * The screen went off, or the app went out of sight: a request the page
     * has not taken is dropped, so that no page starts listening later with
     * nobody there. Answers whether there was one.
     */
    fun givenUp(): Boolean {
        val was = waiting()
        since = null
        return was
    }

    /** What the cover shows for the page's `assist-state`, which also keeps the words for it. */
    fun cover(state: String, text: String?): Cover {
        unansweredSince = null
        if (state in WITH_WORDS && !text.isNullOrBlank()) words = text
        val cover = coverOf(state)
        if (!cover.words) words = null
        silence = null
        return cover
    }

    /** The answer on the cover will not be heard, and the cover is to say [why]. */
    fun silenced(why: String) {
        silence = why
    }

    /**
     * The page's text as the cover shows it: under an answer that is not
     * heard, the reason. The cover is drawn again when an unlock is asked
     * for and when the user backs out of it, and the reason stays.
     */
    fun detail(cover: Cover, text: String?): String? {
        val why = silence
        return if (cover == Cover.ANSWER && text != null && why != null) "$text\n\n$why" else text
    }

    /** What the cover over the lock screen shows: a title, whether to show the words, and its buttons. */
    enum class Cover(val words: Boolean, val buttons: List<Button>) {
        /** The gesture came and the page has not started listening yet. */
        STARTING(false, listOf(Button.DONE)),
        LISTENING(true, listOf(Button.STOP)),
        WRITING(true, emptyList()),

        /** Android's prompt is up over it, so it has no buttons and its words keep to the top. */
        UNLOCK_TO_SEND(true, emptyList()),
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

        /** Ask Android to unlock: then the page counts down and sends the words. */
        UNLOCK,

        /** Throw the words away and go back to the lock screen. */
        DISCARD,

        /** Go back to the lock screen. */
        DONE,
    }

    companion object {
        /** How long a request waits for the page, in milliseconds. */
        const val WAIT_MS = 15_000L

        /** The page's states whose text is the user's words. An error's is not. */
        private val WITH_WORDS = setOf("listening", "transcribing", "sending", "kept", "unsure", "asking")

        /** The most of the words the cover shows in large letters, about six lines on a phone. */
        const val LARGE_CHARS = 150

        /** The most it shows at all, about what is said in the longest dictation. */
        const val MOST_CHARS = 500

        /**
         * Whether the microphone is open, or about to be, with this cover
         * up. If the app stops showing over the lock screen then, the page
         * has to be told, or it would go on listening with nothing to say so.
         */
        fun listens(cover: Cover?): Boolean = cover == Cover.STARTING || cover == Cover.LISTENING

        /** The buttons the cover has: none while Android's prompt is over it ([asking]). */
        fun buttons(cover: Cover, asking: Boolean): List<Button> = if (asking) emptyList() else cover.buttons

        /** What the cover shows once Android is asked to unlock from it. */
        fun asked(cover: Cover): Cover = if (cover.words) Cover.UNLOCK_TO_SEND else cover

        /** What it shows when the user backs out of that, without waiting for the page to say so. */
        fun backedOut(cover: Cover): Cover = if (cover == Cover.UNLOCK_TO_SEND) Cover.NOT_SENT else cover

        /**
         * The most of [words] the cover has room for: the end, cut at a
         * word, since the newest words are the ones to check. While the
         * prompt is up or the user is speaking they are large ([LARGE_CHARS]).
         */
        fun fitted(words: String, cover: Cover): String {
            val most = if (cover.words && Button.UNLOCK in cover.buttons) MOST_CHARS else LARGE_CHARS
            if (words.length <= most) return words
            val end = words.takeLast(most)
            val space = end.indexOf(' ')
            return "\u2026" + if (space in 0 until end.length - 1) end.substring(space + 1) else end
        }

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
