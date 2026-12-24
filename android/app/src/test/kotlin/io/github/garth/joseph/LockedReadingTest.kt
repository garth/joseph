package io.github.garth.joseph

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LockedReadingTest {
    private var now = 1_000L
    private val rule = LockedReading { now }

    @Test
    fun nothingIsReadWhileThePhoneIsLocked() {
        assertFalse(rule.mayStart(locked = true))
        assertTrue(rule.mayStart(locked = false))
        // A reading started unlocked stops when the phone locks.
        assertTrue(rule.stopOnLock())
    }

    @Test
    fun theReplyToTheAssistJustSentIsRead() {
        rule.assistSent()
        now += 30_000
        assertTrue(rule.mayStart(locked = true))
        assertFalse(rule.stopOnLock())
        // Only the first reading after it.
        assertFalse(rule.mayStart(locked = true))
        assertTrue(rule.stopOnLock())
    }

    @Test
    fun theReplyStartedUnlockedGoesOnOnceThePhoneLocks() {
        rule.assistSent()
        assertTrue(rule.mayStart(locked = false))
        assertFalse(rule.stopOnLock())
    }

    @Test
    fun aReplyLongAfterTheAssistIsNotRead() {
        rule.assistSent()
        now += LockedReading.REPLY_MS + 1
        assertFalse(rule.mayStart(locked = true))
    }
}
