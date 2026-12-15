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
 */
object Back {
    enum class Step { CLOSE_LAYER, PREVIOUS_PAGE, LEAVE }

    /** The step for Back, with something open over a page the app can speak to, and history behind it. */
    fun step(layerOpen: Boolean, canGoBack: Boolean): Step = when {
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
    fun taken(layerOpen: Boolean, canGoBack: Boolean): Boolean = step(layerOpen, canGoBack) != Step.LEAVE
}
