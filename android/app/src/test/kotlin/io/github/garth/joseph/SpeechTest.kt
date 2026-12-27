package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SpeechTest {
    @Test
    fun eachPieceIsNamedForItsReadingAndPlace() {
        assertEquals("r3|0|2", Speech.utterance("r3", 0, 2))
        assertEquals(Triple("r3", 1, 2), Speech.parse("r3|1|2"))
        assertNull(Speech.parse("r3|2|2"))
        assertNull(Speech.parse("r3|x|2"))
        assertNull(Speech.parse("someone else's"))
    }

    @Test
    fun thePagesPiecesAreCheckedBeforeTheyAreRead() {
        assertEquals(listOf("One.", "Two."), Speech.pieces(listOf(" One. ", "", 3, null, "Two.")))
        assertEquals(Speech.LONGEST_CHUNK, Speech.pieces(listOf("a".repeat(5_000))).single().length)
        assertEquals(Speech.MOST_CHUNKS, Speech.pieces(List(500) { "x" }).size)
    }

    @Test
    fun theIdMustBeShortAndPlain() {
        assertEquals("r1", Speech.safeId("r1"))
        assertNull(Speech.safeId(""))
        assertNull(Speech.safeId(null))
        assertNull(Speech.safeId("a|b"))
        assertNull(Speech.safeId("r".repeat(65)))
    }

    @Test
    fun whatThePageIsTold() {
        val told = Speech.state("r1", "done")
        assertEquals("speech", told.getString("type"))
        assertEquals("r1", told.getString("id"))
        assertEquals("done", told.getString("state"))
    }

    @Test
    fun aStopWhileTheEngineStartsForgetsTheReading() {
        val waiting = Speech.Waiting()
        assertNull(waiting.speak("r1", listOf("One.")))
        assertEquals("r1", waiting.stop())
        val (reading, info) = waiting.take()
        assertNull(reading)
        assertFalse(info)
    }

    @Test
    fun aReadingThatWaitsForTheEngineCountsAsOneUntilItIsTakenOrStopped() {
        val waiting = Speech.Waiting()
        waiting.info()
        assertFalse(waiting.reads)
        waiting.speak("r1", listOf("One."))
        assertTrue(waiting.reads)
        waiting.take()
        assertFalse(waiting.reads)
        waiting.speak("r2", listOf("Two."))
        waiting.stop()
        assertFalse(waiting.reads)
    }

    @Test
    fun aReadingAskedForMeanwhileReplacesTheOneBefore() {
        val waiting = Speech.Waiting()
        waiting.speak("r1", listOf("One."))
        assertEquals("r1", waiting.speak("r2", listOf("Two.")))
        // The settings asking about the voice does not drop the reading.
        waiting.info()
        val (reading, info) = waiting.take()
        assertEquals("r2" to listOf("Two."), reading)
        assertTrue(info)
        assertNull(waiting.take().first)
    }

    @Test
    fun aPieceTheEngineRefusesStopsTheRest() {
        val queued = mutableListOf<String>()
        val ok = Speech.queue(listOf("a", "b", "c")) { chunk, _ ->
            queued += chunk
            if (chunk == "b") Speech.ERROR else 0
        }
        assertFalse(ok)
        assertEquals(listOf("a", "b"), queued)
        assertTrue(Speech.queue(listOf("a")) { _, _ -> 0 })
    }
}
