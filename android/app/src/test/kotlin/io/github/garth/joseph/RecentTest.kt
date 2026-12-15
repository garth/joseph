package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RecentTest {
    @Test
    fun aNumberThatWasShownIsRemembered() {
        val recent = Recent(null)
        assertFalse(12L in recent)
        recent.add(12)
        assertTrue(12L in recent)
        assertFalse(13L in recent)
    }

    @Test
    fun itComesBackFromItsText() {
        val recent = Recent(null)
        recent.add(12)
        recent.add(13)
        assertEquals("12,13", recent.toString())

        val again = Recent(recent.toString())
        assertTrue(12L in again)
        assertTrue(13L in again)
        // Shown twice, it is kept once.
        again.add(12)
        assertEquals("12,13", again.toString())
    }

    @Test
    fun theOldestAreForgottenPastTheLimit() {
        val recent = Recent(null, limit = 3)
        for (id in 1L..5L) recent.add(id)
        assertEquals("3,4,5", recent.toString())
        assertFalse(1L in recent)
        assertEquals("4,5,6", Recent("1,2,3,4,5,6", limit = 3).toString())
    }

    @Test
    fun textThatIsNotNumbersIsPassedOver() {
        assertEquals("", Recent("").toString())
        assertEquals("7,9", Recent("7, x,,9,").toString())
    }
}
