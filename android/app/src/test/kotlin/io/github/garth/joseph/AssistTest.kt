package io.github.garth.joseph

import io.github.garth.joseph.Assist.Button
import io.github.garth.joseph.Assist.Cover
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AssistTest {
    private var now = 1_000L
    private val assist = Assist { now }

    @Test
    fun aRequestWaitsForThePageUntilTaken() {
        assertFalse(assist.waiting())
        assist.requested()
        assertTrue(assist.waiting())
        now += 5_000
        assertTrue(assist.waiting())
        assist.taken()
        assertFalse(assist.waiting())
    }

    @Test
    fun aRequestTooOldIsDropped() {
        assist.requested()
        now += Assist.WAIT_MS + 1
        assertFalse(assist.waiting())
        now -= 10_000
        // Once dropped it stays dropped.
        assertFalse(assist.waiting())
    }

    @Test
    fun theCoverFollowsTheDictation() {
        assertEquals(Cover.LISTENING, assist.cover("listening", null))
        assertEquals(listOf(Button.STOP), Cover.LISTENING.buttons)
        assertEquals(Cover.WRITING, assist.cover("transcribing", null))
        assertEquals(Cover.UNLOCK_TO_SEND, assist.cover("sending", "Book a table"))
        assertEquals("Book a table", assist.words)
        // The words stay while they are not sent.
        assertEquals(Cover.NOT_SENT, assist.cover("kept", null))
        assertEquals("Book a table", assist.words)
        assertEquals(listOf(Button.DISCARD, Button.UNLOCK), Cover.NOT_SENT.buttons)
        assertEquals(Cover.CLOSE, assist.cover("idle", null))
        assertNull(assist.words)
    }

    @Test
    fun aDraftsWordsAreNeverShown() {
        assertEquals(Cover.DRAFT, assist.cover("draft", "secret draft"))
        assertNull(assist.words)
        assertFalse(Cover.DRAFT.words)
    }

    @Test
    fun theEndsOfADictation() {
        assertEquals(Cover.NOTHING, Assist.coverOf("nothing"))
        assertEquals(Cover.FAILED, Assist.coverOf("error"))
        assertEquals(Cover.CLOSE, Assist.coverOf("sent"))
        assertEquals(Cover.CLOSE, Assist.coverOf("something new"))
    }

    @Test
    fun aNewGestureForgetsTheWords() {
        assist.cover("sending", "Old words")
        assist.requested()
        assertNull(assist.words)
    }

    @Test
    fun theGesturesIntents() {
        assertTrue("android.intent.action.ASSIST" in Assist.ACTIONS)
        assertFalse("android.intent.action.MAIN" in Assist.ACTIONS)
    }
}
