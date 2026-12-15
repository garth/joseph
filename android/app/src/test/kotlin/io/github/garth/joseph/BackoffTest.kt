package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class BackoffTest {
    @Test
    fun theWaitsGrowToFiveMinutesAndStayThere() {
        val backoff = Backoff { 0.5 }
        val waits = (1..10).map { backoff.next() }
        assertEquals(listOf<Long>(1_000, 2_000, 5_000, 15_000, 30_000, 60_000, 120_000, 300_000, 300_000, 300_000), waits)
    }

    @Test
    fun aSuccessStartsThemAgain() {
        val backoff = Backoff { 0.5 }
        repeat(5) { backoff.next() }
        backoff.reset()
        assertEquals(1_000, backoff.next())
    }

    @Test
    fun eachWaitIsVariedByAFifthEitherWay() {
        assertEquals(800, Backoff { 0.0 }.next())
        assertTrue(Backoff { 0.999 }.next() in 1_190..1_200)
    }
}
