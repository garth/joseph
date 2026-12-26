package io.github.garth.joseph

/**
 * What the Back button does, decided apart from Android so that it can be
 * unit-tested.
 *
 * Whatever is open over the page is closed first, topmost first, as a
 * browser's back gesture closes a dialog: a viewer (the document viewer,
 * or the image viewer, which can be open over it), a header overlay
 * (workspaces, history, memory, schedules, settings, widgets, usage), the
 * phone's menu or the conversation's topic list. The page keeps them in one
 * stack (assets/js/viewers.js), is asked to close the topmost, and says whether
 * anything is still open. Then Back goes back a page, and from the first
 * page it leaves the app, as Android does when the app does not take Back
 * at all.
 *
 * Over the lock screen the page is covered (Assist), and Back goes back to
 * the lock screen, never to the page behind the cover.
 */
object Back {
    enum class Step { CLOSE_LAYER, PREVIOUS_PAGE, LEAVE, LEAVE_COVER }

    /**
     * The step for Back, with something open over a page the app can speak
     * to, history behind it, and whether the page is covered over the lock
     * screen.
     */
    fun step(layerOpen: Boolean, canGoBack: Boolean, covered: Boolean = false): Step = when {
        covered -> Step.LEAVE_COVER
        layerOpen -> Step.CLOSE_LAYER
        canGoBack -> Step.PREVIOUS_PAGE
        else -> Step.LEAVE
    }

    /**
     * The step once the page, asked to close what was open, says nothing
     * was open by then (it closed some other way meanwhile): Back does
     * what it does with nothing open.
     */
    fun afterUnhandled(canGoBack: Boolean): Step = step(layerOpen = false, canGoBack = canGoBack)

    /** Whether the app takes Back itself. When it does not, Android leaves the app. */
    fun taken(layerOpen: Boolean, canGoBack: Boolean, covered: Boolean = false): Boolean =
        step(layerOpen, canGoBack, covered) != Step.LEAVE
}
