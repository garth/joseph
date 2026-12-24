package io.github.garth.joseph

/**
 * Push-to-talk from buttons the page cannot hear itself (issue #114).
 *
 * Android's WebView never passes the volume keys or a wired headset's
 * button to a page, so when the page's settings choose one of those, the
 * page tells the app (`ptt-key`), and [key] says what to do with each of
 * its events. Every press and release the app hears, whatever the button,
 * goes to the page as `ptt` with a source ("key" here, "flic" for a Flic
 * button later), and the page drives the same dictation as for a key it
 * hears itself (assets/js/ptt.js). A press of the key also names it
 * ([message]), so that the page can tell a press of a key it chose a
 * moment before the app heard of another.
 *
 * The page hears one press and one release for each hold: repeats are
 * eaten, a second press of a held source is not passed on, and [releaseAll]
 * lets go of everything held when the app goes to the background, since no
 * release would come then. [lostFocus] lets go of the key alone when the
 * window loses the focus without the app pausing (the notification shade,
 * a dialog): the key's release then goes to that window, while a Flic
 * button is heard over Bluetooth whatever has the focus.
 *
 * [stale] is the rule for a Flic button's queued events, kept here so that
 * it is tested before the button arrives.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
class PushToTalk {
    /** What the activity does with a key event. */
    enum class Key {
        /** Not ours: Android and the page deal with it as usual. */
        PASS,

        /** Ours, but it changes nothing (a repeat): nobody else gets it. */
        EAT,

        /** Tell the page the button went down. */
        DOWN,

        /** Tell the page the button came up. */
        UP,
    }

    /** The key the page chose, by Android's key code, or null for none. */
    var keyCode: Int? = null
        private set

    /** The same key by its name in assets/js/ptt.js, or null for none. */
    var keyName: String? = null
        private set

    private val held = mutableSetOf<String>()

    /**
     * The page chose a key (by the name in assets/js/ptt.js), or none. A
     * name the app does not catch is none. Answers whether a held key was
     * let go by the change, which the page must then be told.
     */
    fun choose(name: String?): Boolean {
        val code = name?.let { KEYS[it] }
        if (code == keyCode) return false
        keyCode = code
        keyName = if (code == null) null else name
        return held.remove(KEY_SOURCE)
    }

    /** A key event: its code, whether it went down, and Android's count of its repeats. */
    fun key(code: Int, down: Boolean, repeat: Int): Key {
        if (code != keyCode) return Key.PASS
        if (down) return if (repeat == 0 && press(KEY_SOURCE, true)) Key.DOWN else Key.EAT
        return if (press(KEY_SOURCE, false)) Key.UP else Key.EAT
    }

    /**
     * A button of `source` went down or up. Answers whether the page must
     * be told: only a change is.
     */
    fun press(source: String, down: Boolean): Boolean = if (down) held.add(source) else held.remove(source)

    /** Lets go of every source held. Answers them, each to be told to the page as up. */
    fun releaseAll(): List<String> {
        val all = held.toList()
        held.clear()
        return all
    }

    /** The window lost the focus. Answers whether the key was held, which the page must then be told is up. */
    fun lostFocus(): Boolean = held.remove(KEY_SOURCE)

    /** A new page: it has chosen nothing yet, and holds nothing. */
    fun reset() {
        keyCode = null
        keyName = null
        held.clear()
    }

    /**
     * The fields of the `ptt` message telling the page that `source` went
     * down or up. A press of the key names it (`key`), from version 0.3.1.
     */
    fun message(source: String, down: Boolean): Map<String, Any> = buildMap {
        put("type", "ptt")
        put("down", down)
        put("source", source)
        if (down && source == KEY_SOURCE) keyName?.let { put("key", it) }
    }

    companion object {
        /** The source the page is told for a key the app caught. */
        const val KEY_SOURCE = "key"

        /**
         * The keys the app catches, by their names in assets/js/ptt.js. The
         * codes are Android's KeyEvent.KEYCODE_VOLUME_DOWN, _VOLUME_UP and
         * _HEADSETHOOK, written out so that this file needs no Android.
         */
        val KEYS = mapOf(
            "VolumeDown" to 25,
            "VolumeUp" to 24,
            "HeadsetHook" to 79,
        )

        /** How old a queued Flic event may be and still be acted on. */
        const val STALE_MS = 15_000L

        /**
         * Whether a Flic button's event is too old to act on: one that was
         * queued while the button was away, and happened more than
         * [STALE_MS] before the button was ready again. The times are the
         * library's, from the same clock (Flic2Button.getReadyTimestamp and
         * Flic2ButtonEvent.getTimestamp).
         */
        fun stale(wasQueued: Boolean, readyAt: Long, at: Long): Boolean = wasQueued && readyAt - at > STALE_MS
    }
}
