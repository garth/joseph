package io.github.garth.joseph

/**
 * Keeps a touch going when the window loses focus for a moment while a
 * finger is down, and says when that touch ends.
 *
 * When its window loses focus, Chromium resets its gesture detection, and
 * the page gets pointercancel and touchcancel for a finger that is still
 * on the screen. After that the page hears nothing more of that touch, not
 * even its release (GestureListenerManagerImpl.onWindowFocusChanged in
 * Chromium). Another app can take the focus without being seen: an
 * accessibility service that reads the clipboard adds a window of one pixel
 * and takes it away again, because Android lets only the focused app read
 * the clipboard. While the microphone is held for dictation, that ended the
 * hold, and letting go no longer stopped the recording.
 *
 * So a loss of focus while a finger is down is held back. If the focus
 * comes back before the finger leaves the screen, the WebView never hears
 * of it; if it is still gone at the end of the touch, it is passed on
 * then.
 *
 * The page can also ask to hear when the touch in progress ends, for a
 * touch that was cancelled all the same ([watch]).
 *
 * Nothing here needs Android, so it is tested on its own.
 */
class TouchFocus {
    /** Whether a finger is on the screen. */
    var touching = false
        private set

    /** A loss of focus that has not been passed on yet. */
    private var held = false

    /** The page waits to hear when the touch in progress ends. */
    private var watching = false

    /** The first finger came down. */
    fun down() {
        touching = true
        // A watch is for the touch that was in progress when it was asked for.
        watching = false
    }

    /**
     * The last finger left the screen, or Android cancelled the touch. The
     * answer says whether to pass on a loss of focus that was held back,
     * and whether to tell the page that the touch it watched has ended.
     */
    fun up(): End {
        touching = false
        val end = End(loseFocus = held, released = watching)
        held = false
        watching = false
        return end
    }

    /** The window's focus changed: whether to pass it on to the WebView now. */
    fun focusChanged(hasFocus: Boolean): Boolean {
        if (!hasFocus && touching) {
            held = true
            return false
        }
        if (hasFocus && held) {
            // The WebView was never told that the focus had gone.
            held = false
            return false
        }
        return true
    }

    /**
     * The page asks to be told when the touch in progress ends. The answer
     * is true when no touch is in progress, which means it has ended
     * already.
     */
    fun watch(): Boolean {
        if (!touching) return true
        watching = true
        return false
    }

    data class End(val loseFocus: Boolean, val released: Boolean)
}
