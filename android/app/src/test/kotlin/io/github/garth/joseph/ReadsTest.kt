package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReadsTest {
    private val minute = 60_000L
    private val start = 1_797_300_000_000L

    @Test
    fun theFirstReadIsAllowed() {
        assertTrue(Reads(null).allows(start))
        assertTrue(Reads("").allows(start))
        assertTrue(Reads("not a time").allows(start))
    }

    @Test
    fun anotherIsNotAllowedTooSoonAfterTheLast() {
        val reads = Reads(null, every = 30_000, hourly = 12)
        assertEquals(1, reads.add(start))
        assertFalse(reads.allows(start + 1))
        assertFalse(reads.allows(start + 29_999))
        assertTrue(reads.allows(start + 30_000))
    }

    @Test
    fun onlySoManyAreAllowedInAnHourHoweverTheyAreSpaced() {
        val reads = Reads(null, every = 0, hourly = 3)
        assertEquals(1, reads.add(start))
        assertEquals(2, reads.add(start + minute))
        assertEquals(3, reads.add(start + 2 * minute))
        assertFalse(reads.allows(start + 3 * minute))
        assertFalse(reads.allows(start + 59 * minute))
        // The first is an hour old, and no longer counts.
        assertTrue(reads.allows(start + 60 * minute))
        assertEquals(3, reads.add(start + 60 * minute))
    }

    @Test
    fun itIsKeptAsTextAndOnlyTheLastHourOfIt() {
        val reads = Reads(null, every = 0, hourly = 12)
        reads.add(start)
        reads.add(start + minute)
        assertEquals("$start,${start + minute}", reads.toString())

        val later = Reads(reads.toString(), every = 0, hourly = 12)
        assertEquals(2, later.add(start + 60 * minute + 1))
        assertEquals("${start + minute},${start + 60 * minute + 1}", later.toString())
    }

    @Test
    fun aTimeFromBeforeTheClockWasSetBackDoesNotLockThePhoneOut() {
        val reads = Reads("${start + 600 * minute}", every = 30_000, hourly = 12)
        assertTrue(reads.allows(start))
        assertEquals(1, reads.add(start))
    }

    @Test
    fun thePhonesOwnLimitsAreHalfAMinuteAndTwelveAnHour() {
        val reads = Reads(null)
        for (n in 0 until 12) {
            assertTrue(reads.allows(start + n * 31_000))
            reads.add(start + n * 31_000)
        }
        assertFalse(reads.allows(start + 12 * 31_000))
        assertFalse(Reads("$start").allows(start + 29_000))
    }
}
