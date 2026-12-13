package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BackTest {
    @Test
    fun `an open viewer is closed before the page is left`() {
        assertEquals(Back.Step.CLOSE_VIEWER, Back.step(viewerOpen = true, canGoBack = true))
        // Even on the first page, where Back would otherwise leave the app.
        assertEquals(Back.Step.CLOSE_VIEWER, Back.step(viewerOpen = true, canGoBack = false))
        assertTrue(Back.taken(viewerOpen = true, canGoBack = false))
    }

    @Test
    fun `with no viewer open Back goes back a page, or leaves from the first`() {
        assertEquals(Back.Step.PREVIOUS_PAGE, Back.step(viewerOpen = false, canGoBack = true))
        assertEquals(Back.Step.LEAVE, Back.step(viewerOpen = false, canGoBack = false))
        assertTrue(Back.taken(viewerOpen = false, canGoBack = true))
        assertFalse(Back.taken(viewerOpen = false, canGoBack = false))
    }
}
