package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BackTest {
    @Test
    fun `whatever is open over the page is closed before the page is left`() {
        assertEquals(Back.Step.CLOSE_LAYER, Back.step(layerOpen = true, canGoBack = true))
        // Even on the first page, where Back would otherwise leave the app:
        // an overlay or the menu open on the conversation, say.
        assertEquals(Back.Step.CLOSE_LAYER, Back.step(layerOpen = true, canGoBack = false))
        assertTrue(Back.taken(layerOpen = true, canGoBack = false))
    }

    @Test
    fun `with nothing open Back goes back a page, or leaves from the first`() {
        assertEquals(Back.Step.PREVIOUS_PAGE, Back.step(layerOpen = false, canGoBack = true))
        assertEquals(Back.Step.LEAVE, Back.step(layerOpen = false, canGoBack = false))
        assertTrue(Back.taken(layerOpen = false, canGoBack = true))
        assertFalse(Back.taken(layerOpen = false, canGoBack = false))
    }

    @Test
    fun `when the page had nothing left to close, Back does what it does with nothing open`() {
        // The overlay closed by a tap outside it just as Back was pressed.
        assertEquals(Back.Step.PREVIOUS_PAGE, Back.afterUnhandled(canGoBack = true))
        assertEquals(Back.Step.LEAVE, Back.afterUnhandled(canGoBack = false))
    }

    @Test
    fun `over the lock screen Back goes back to it, and never reaches the page`() {
        assertEquals(Back.Step.LEAVE_COVER, Back.step(layerOpen = true, canGoBack = true, covered = true))
        assertEquals(Back.Step.LEAVE_COVER, Back.step(layerOpen = false, canGoBack = false, covered = true))
        assertTrue(Back.taken(layerOpen = false, canGoBack = false, covered = true))
    }
}
