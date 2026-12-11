package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TouchFocusTest {
    @Test
    fun `with no finger down a change of focus goes straight to the WebView`() {
        val touch = TouchFocus()
        assertTrue(touch.focusChanged(false))
        assertTrue(touch.focusChanged(true))
    }

    @Test
    fun `focus taken and given back during a hold never reaches the WebView`() {
        // An accessibility service's window of one pixel, there for 50 ms.
        val touch = TouchFocus()
        touch.down()
        assertFalse(touch.focusChanged(false))
        assertFalse(touch.focusChanged(true))
        assertEquals(TouchFocus.End(loseFocus = false, released = false), touch.up())
    }

    @Test
    fun `focus still gone when the finger lifts is passed on then`() {
        val touch = TouchFocus()
        touch.down()
        assertFalse(touch.focusChanged(false))
        assertEquals(TouchFocus.End(loseFocus = true, released = false), touch.up())
        // Back to normal afterwards.
        assertTrue(touch.focusChanged(true))
    }

    @Test
    fun `the page hears when the touch it watches ends`() {
        val touch = TouchFocus()
        touch.down()
        assertFalse(touch.watch())
        assertEquals(TouchFocus.End(loseFocus = false, released = true), touch.up())
        // Only that touch: the next one ends unheard.
        touch.down()
        assertEquals(TouchFocus.End(loseFocus = false, released = false), touch.up())
    }

    @Test
    fun `a watch asked for with no finger down is answered at once`() {
        val touch = TouchFocus()
        assertTrue(touch.watch())
        touch.down()
        assertEquals(TouchFocus.End(loseFocus = false, released = false), touch.up())
    }

    @Test
    fun `a watch is for the touch in progress, not the next one`() {
        val touch = TouchFocus()
        touch.down()
        assertFalse(touch.watch())
        // Android cancelled the touch: it has ended all the same.
        assertTrue(touch.up().released)
        touch.down()
        assertFalse(touch.up().released)
    }
}
