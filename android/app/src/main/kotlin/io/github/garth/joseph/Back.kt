package io.github.garth.joseph

/**
 * What the Back button does, decided apart from Android so that it can be
 * unit-tested.
 *
 * A viewer open over the page (the document viewer, or the image viewer,
 * which can be open over it) is closed first, as a browser's back gesture
 * closes a dialog: the page is asked to close the topmost one, and says
 * whether any is still open. Then Back goes back a page, and from the
 * first page it leaves the app, as Android does when the app does not
 * take Back at all.
 */
object Back {
    enum class Step { CLOSE_VIEWER, PREVIOUS_PAGE, LEAVE }

    /** The step for Back, with a viewer open on a page the app can speak to, and history behind it. */
    fun step(viewerOpen: Boolean, canGoBack: Boolean): Step = when {
        viewerOpen -> Step.CLOSE_VIEWER
        canGoBack -> Step.PREVIOUS_PAGE
        else -> Step.LEAVE
    }

    /** Whether the app takes Back itself. When it does not, Android leaves the app. */
    fun taken(viewerOpen: Boolean, canGoBack: Boolean): Boolean = step(viewerOpen, canGoBack) != Step.LEAVE
}
