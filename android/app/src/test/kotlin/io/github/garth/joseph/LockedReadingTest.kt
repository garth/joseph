package io.github.garth.joseph

import org.junit.Assert.assertEquals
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
    fun aQuickAnswerStopsWhenTheScreenGoesOff() {
        rule.answer()
        assertTrue(rule.stopOnLock())
        // It does so even when a reply to an earlier gesture was being read.
        rule.assistSent()
        assertTrue(rule.mayStart(locked = true))
        assertFalse(rule.stopOnLock())
        rule.answer()
        assertTrue(rule.stopOnLock())
    }

    @Test
    fun aQuickAnswerDoesNotUseUpTheReplysTurn() {
        rule.assistSent()
        rule.answer()
        assertTrue(rule.mayStart(locked = true))
    }

    @Test
    fun aReplyLongAfterTheAssistIsNotRead() {
        rule.assistSent()
        now += LockedReading.REPLY_MS + 1
        assertFalse(rule.mayStart(locked = true))
    }

    @Test
    fun theReplyIsDueUntilItComesOrItsTimeIsOver() {
        assertEquals(0L, rule.dueFor())
        rule.assistSent(aloud = true)
        assertEquals(LockedReading.REPLY_MS, rule.dueFor())
        now += LockedReading.REPLY_MS - 1
        assertEquals(1L, rule.dueFor())
        now += 5
        assertEquals(0L, rule.dueFor())

        rule.assistSent(aloud = true)
        rule.mayStart(locked = true)
        assertEquals(0L, rule.dueFor())
    }

    @Test
    fun noReplyIsDueWhenThePageWillNotReadIt() {
        rule.assistSent(aloud = false)
        assertEquals(0L, rule.dueFor())
        // It may be read all the same, should read-aloud be turned on meanwhile.
        assertTrue(rule.mayStart(locked = true))
    }

    @Test
    fun aReplyTheUserStoppedWaitingForIsNotReadToALockedPhone() {
        rule.assistSent(aloud = true)
        rule.replyUnwanted()
        assertEquals(0L, rule.dueFor())
        assertFalse(rule.mayStart(locked = true))
        assertTrue(rule.mayStart(locked = false))
    }
}
