package io.github.garth.joseph

import io.github.garth.joseph.ReadingHold.For.READING
import io.github.garth.joseph.ReadingHold.For.REPLY
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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

    @Test
    fun theServiceRunsForAsLongAsTheReading() {
        hold.want(READING)
        hold.began()
        // The next piece, or the next reply, changes nothing.
        hold.want(READING)
        assertEquals(listOf("start"), done)
        hold.want(null)
        assertEquals(listOf("start", "stop"), done)
        hold.want(null)
        assertEquals(listOf("start", "stop"), done)
    }

    @Test
    fun aReadingOverBeforeTheServiceHasBegunStopsItOnlyOnceItHas() {
        // Android ends an app that stops the service sooner.
        hold.want(READING)
        hold.want(null)
        assertEquals(listOf("start"), done)
        hold.began()
        assertEquals(listOf("start", "stop"), done)
    }

    @Test
    fun aReadingStoppedAndStartedAgainMeanwhileKeepsTheOneService() {
        hold.want(READING)
        hold.want(null)
        hold.want(READING)
        hold.began()
        assertEquals(listOf("start"), done)
    }

    @Test
    fun theNotificationChangesWhenTheReplyComes() {
        hold.want(REPLY)
        hold.began()
        hold.want(READING)
        assertEquals(listOf("start", "show READING"), done)
    }

    @Test
    fun aStartAndroidRefusesIsTriedAgain() {
        allowed = false
        hold.want(READING)
        assertEquals(listOf("refused"), done)
        allowed = true
        hold.want(READING)
        assertEquals(listOf("refused", "start"), done)
    }

    @Test
    fun aServiceThatAndroidEndedIsStartedForTheNextReading() {
        hold.want(READING)
        hold.began()
        hold.ended()
        hold.want(null)
        hold.want(READING)
        assertEquals(listOf("start", "start"), done)
    }

    @Test
    fun itIsWantedForAReadingAndForTheGesturesReplyWhileThatIsDue() {
        assertEquals(READING, ReadingHold.what(reading = true, dueFor = 0))
        assertEquals(READING, ReadingHold.what(reading = true, dueFor = 5_000))
        assertEquals(REPLY, ReadingHold.what(reading = false, dueFor = 5_000))
        assertNull(ReadingHold.what(reading = false, dueFor = 0))
    }
}
