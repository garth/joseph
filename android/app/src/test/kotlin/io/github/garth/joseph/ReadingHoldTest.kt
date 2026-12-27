package io.github.garth.joseph

import io.github.garth.joseph.ReadingHold.For.READING
import io.github.garth.joseph.ReadingHold.For.REPLY
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

class ReadingHoldTest {
    private val done = mutableListOf<String>()
    private var allowed = true
    private val hold = ReadingHold(object : ReadingHold.Service {
        override fun start(): Boolean {
            done += if (allowed) "start" else "refused"
            return allowed
        }

        override fun show(what: ReadingHold.For) {
            done += "show $what"
        }

        override fun stop() {
            done += "stop"
        }
    })

    private var stopped = 0
    private val activity: () -> Unit = { stopped++ }

    @Before
    fun open() = hold.open(activity)

    @Test
    fun theServiceRunsForAsLongAsTheReading() {
        hold.want(activity, READING)
        hold.began()
        // The next piece, or the next reply, changes nothing.
        hold.want(activity, READING)
        assertEquals(listOf("start"), done)
        hold.want(activity, null)
        assertEquals(listOf("start", "stop"), done)
        hold.want(activity, null)
        assertEquals(listOf("start", "stop"), done)
    }

    @Test
    fun aReadingOverBeforeTheServiceHasBegunStopsItOnlyOnceItHas() {
        // Android ends an app that stops the service sooner.
        hold.want(activity, READING)
        hold.want(activity, null)
        assertEquals(listOf("start"), done)
        hold.began()
        assertEquals(listOf("start", "stop"), done)
    }

    @Test
    fun aReadingStoppedAndStartedAgainMeanwhileKeepsTheOneService() {
        hold.want(activity, READING)
        hold.want(activity, null)
        hold.want(activity, READING)
        hold.began()
        assertEquals(listOf("start"), done)
    }

    @Test
    fun theNotificationChangesWhenTheReplyComes() {
        hold.want(activity, REPLY)
        hold.began()
        hold.want(activity, READING)
        assertEquals(listOf("start", "show READING"), done)
    }

    @Test
    fun aStartAndroidRefusesIsTriedAgain() {
        allowed = false
        hold.want(activity, READING)
        assertEquals(listOf("refused"), done)
        allowed = true
        hold.want(activity, READING)
        assertEquals(listOf("refused", "start"), done)
    }

    @Test
    fun aServiceThatAndroidEndedIsStartedForTheNextReading() {
        hold.want(activity, READING)
        hold.began()
        hold.ended()
        hold.want(activity, null)
        hold.want(activity, READING)
        assertEquals(listOf("start", "start"), done)
    }

    @Test
    fun itIsWantedForAReadingAndForTheGesturesReplyWhileThatIsDue() {
        assertEquals(READING, ReadingHold.what(reading = true, dueFor = 0))
        assertEquals(READING, ReadingHold.what(reading = true, dueFor = 5_000))
        assertEquals(REPLY, ReadingHold.what(reading = false, dueFor = 5_000))
        assertNull(ReadingHold.what(reading = false, dueFor = 0))
    }

    @Test
    fun anActivityThatReplacesAnotherEndsWhatThatOneWanted() {
        for (what in listOf(READING, REPLY)) {
            done.clear()
            hold.open(activity)
            hold.want(activity, what)
            hold.began()
            // Android creates the new one before it destroys the old one.
            val next: () -> Unit = {}
            hold.open(next)
            assertEquals(listOf("start", "stop"), done)
            // The old one's reading ends only now, and changes nothing.
            hold.want(next, READING)
            hold.began()
            hold.want(activity, null)
            hold.close(activity)
            assertEquals(listOf("start", "stop", "start"), done)
            hold.close(next)
            assertEquals(listOf("start", "stop", "start", "stop"), done)
        }
    }

    @Test
    fun theStopButtonReachesTheActivityThatIsThere() {
        hold.stopReading()
        assertEquals(1, stopped)
        hold.open {}
        hold.stopReading()
        assertEquals(1, stopped)
        hold.open(activity)
        hold.close(activity)
        hold.stopReading()
        assertEquals(1, stopped)
    }
}
