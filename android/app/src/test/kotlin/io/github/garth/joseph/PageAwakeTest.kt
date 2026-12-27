package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PageAwakeTest {
    private var now = 5_000L
    private val awake = PageAwake { now }

    @Test
    fun thePageIsLeftAloneInSightAndWithNothingToRead() {
        assertNull(awake.dueIn(wanted = true))
        awake.hidden()
        assertNull(awake.dueIn(wanted = false))
        awake.shown()
        assertNull(awake.dueIn(wanted = true))
    }

    @Test
    fun itIsStirredBeforeEachMinuteOutOfSightIsUp() {
        awake.hidden()
        assertEquals(PageAwake.EVERY_MS, awake.dueIn(wanted = true))
        now += 10_000
        assertEquals(PageAwake.EVERY_MS - 10_000, awake.dueIn(wanted = true))
        now += PageAwake.EVERY_MS
        // A reading that begins late finds the minute nearly up, or over.
        assertEquals(0L, awake.dueIn(wanted = true))
        awake.stirred()
        assertEquals(PageAwake.EVERY_MS, awake.dueIn(wanted = true))
    }

    @Test
    fun aStirThatEndsOnceTheAppIsBackChangesNothing() {
        awake.hidden()
        awake.shown()
        awake.stirred()
        assertNull(awake.dueIn(wanted = true))
    }
}
