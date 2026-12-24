package io.github.garth.joseph

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UnlocksTest {
    private val unlocks = Unlocks()

    @Test
    fun theUnlockThatWasAskedForCounts() {
        assertFalse(unlocks.asking)
        val request = unlocks.ask()
        assertTrue(unlocks.asking)
        assertTrue(unlocks.succeeded(request))
        assertFalse(unlocks.asking)
        // And counts once.
        assertFalse(unlocks.succeeded(request))
    }

    @Test
    fun aLaterUnlockSendsNothingOnceTheUserBackedOut() {
        val request = unlocks.ask()
        assertTrue(unlocks.failed(request))
        assertFalse(unlocks.asking)
        assertFalse(unlocks.succeeded(request))
    }

    @Test
    fun aLaterUnlockSendsNothingOnceItWasGivenUp() {
        // The screen went off, the app left, or a new gesture came.
        val request = unlocks.ask()
        assertTrue(unlocks.over())
        assertFalse(unlocks.over())
        assertFalse(unlocks.succeeded(request))
        // Android's own word of the cancelled prompt adds nothing.
        assertFalse(unlocks.failed(request))
    }

    @Test
    fun anOldRequestsAnswerDoesNotStandForTheNewOne() {
        val old = unlocks.ask()
        val new = unlocks.ask()
        assertFalse(unlocks.succeeded(old))
        assertFalse(unlocks.failed(old))
        assertFalse(unlocks.waitsFor(old))
        assertTrue(unlocks.waitsFor(new))
        assertTrue(unlocks.succeeded(new))
    }
}
