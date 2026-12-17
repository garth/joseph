package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
}
