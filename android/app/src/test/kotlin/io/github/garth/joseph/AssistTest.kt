package io.github.garth.joseph

import io.github.garth.joseph.Assist.Button
import io.github.garth.joseph.Assist.Cover
import org.json.JSONObject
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
        assertTrue(Assist.gesture("android.intent.action.ASSIST", 0))
        assertFalse(Assist.gesture("android.intent.action.MAIN", 0))
        assertFalse(Assist.gesture(null, 0))
        // No filter takes it, so only an app naming Joseph could send it.
        assertFalse(Assist.gesture("android.intent.action.VOICE_COMMAND", 0))
        // Recents starting the app again with the intent it first had.
        assertFalse(Assist.gesture("android.intent.action.ASSIST", Assist.LAUNCHED_FROM_HISTORY or 0x10000000))
    }

    @Test
    fun onlyTheSystemMayStartADictation() {
        assertEquals("com.android.systemui", Assist.launcherOf("android-app://com.android.systemui"))
        assertEquals("com.example", Assist.launcherOf("android-app://com.example/https/x"))
        assertNull(Assist.launcherOf("https://example.com"))
        assertNull(Assist.launcherOf(null))
        assertNull(Assist.launcherOf("android-app://"))

        assertTrue(Assist.trusted(roleHeld = true, launcherIsSystem = true))
        // Another app sending the intent to Joseph by name.
        assertFalse(Assist.trusted(roleHeld = true, launcherIsSystem = false))
        // Joseph is not the assistant: the gesture did not come to it.
        assertFalse(Assist.trusted(roleHeld = false, launcherIsSystem = true))
    }

    @Test
    fun theCoverHasAWayOutFromTheStart() {
        assertEquals(listOf(Button.DONE), Cover.STARTING.buttons)
        assertEquals(Cover.LOGIN, Assist.coverOf("login"))
        assertEquals(listOf(Button.DONE, Button.UNLOCK), Cover.LOGIN.buttons)
        assertEquals(Cover.LONG, Assist.coverOf("long"))
        assertEquals(listOf(Button.DONE, Button.UNLOCK), Cover.LONG.buttons)
        // Every cover but the last has a button.
        for (cover in Cover.entries - Cover.CLOSE - Cover.WRITING) assertTrue(cover.name, cover.buttons.isNotEmpty())
    }

    @Test
    fun theCoverGivesUpOnAPageThatNeverAnswers() {
        assist.requested()
        assertFalse(assist.unanswered())
        now += Assist.WAIT_MS + 1
        assertTrue(assist.unanswered())
        // A page that has said how the dictation stands has answered.
        assist.requested()
        assist.cover("listening", null)
        now += Assist.WAIT_MS + 1
        assertFalse(assist.unanswered())
    }

    @Test
    fun aMissingOrNullTextIsNone() {
        assertNull(Assist.textOf(JSONObject("""{"state":"error","text":null}""")))
        assertNull(Assist.textOf(JSONObject("""{"state":"error"}""")))
        assertNull(Assist.textOf(JSONObject("""{"state":"error","text":""}""")))
        assertEquals("No microphone", Assist.textOf(JSONObject("""{"state":"error","text":"No microphone"}""")))
    }
}
