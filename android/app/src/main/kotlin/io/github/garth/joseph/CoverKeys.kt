package io.github.garth.joseph

/**
 * Which keys do anything while the app is over the lock screen with its
 * cover over the page. A keyboard can be plugged into a locked phone, and
 * whoever does that must not reach the conversation under the cover: only
 * the keys that work the cover's own buttons, those that change the volume
 * and those Android itself answers are passed on. The page is out of reach
 * of those too (PageView's `covered`).
 *
 * The codes are Android's KeyEvent.KEYCODE_*, written out so that this
 * file needs no Android and is tested on its own.
 */
object CoverKeys {
    private const val META_CTRL = 0x1000
    private const val META_ALT = 0x02
    private const val META_META = 0x10000

    private val PASSED = setOf(
        4, // BACK
        24, 25, 164, // VOLUME_UP, VOLUME_DOWN, VOLUME_MUTE
        // The headset's button and the media keys, which go on to whatever plays music.
        79, 85, 86, 87, 88, 126, 127, // HEADSETHOOK, MEDIA_PLAY_PAUSE, _STOP, _NEXT, _PREVIOUS, _PLAY, _PAUSE
        // From one of the cover's buttons to the next, and pressing one.
        19, 20, 21, 22, 23, // DPAD_UP, _DOWN, _LEFT, _RIGHT, _CENTER
        61, 62, 66, 160, // TAB, SPACE, ENTER, NUMPAD_ENTER
    )

    /** Whether a key is passed on, with `meta` the event's modifiers. A shortcut never is. */
    fun passes(code: Int, meta: Int): Boolean =
        code in PASSED && meta and (META_CTRL or META_ALT or META_META) == 0
}
