package io.github.garth.joseph

/**
 * When to keep the page from being frozen while a reading, or the wait for
 * the gesture's reply, goes on with the app out of sight.
 *
 * Chromium freezes a page once it has been hidden for a minute without
 * making a sound of its own, whatever the app has running, and the app
 * plays the readings itself. A frozen page neither hears of a reply nor
 * asks for the next piece of one. Showing the page for a moment starts the
 * minute again ([PageView.stir]), so that is done before each one is up.
 *
 * Nothing here needs Android, so it is tested on its own. The clock is
 * SystemClock.uptimeMillis, which stands still while the phone sleeps, as
 * Chromium's own does.
 */
class PageAwake(private val clock: () -> Long) {
    /** When the page's minute last began, or null while the app is in sight. */
    private var since: Long? = null

    /** The app went out of sight. */
    fun hidden() {
        since = clock()
    }

    /** The app is in sight. */
    fun shown() {
        since = null
    }

    /** The page was shown for a moment. */
    fun stirred() {
        if (since != null) since = clock()
    }

    /** How long until the page is to be stirred, or null for not at all. */
    fun dueIn(wanted: Boolean): Long? {
        val began = since ?: return null
        return if (wanted) (began + EVERY_MS - clock()).coerceAtLeast(0) else null
    }

    companion object {
        const val EVERY_MS = 45_000L
    }
}
