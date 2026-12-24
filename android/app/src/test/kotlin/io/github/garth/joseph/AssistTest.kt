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
    fun aQuickQuestionShowsItsWordsAndThenTheAnswer() {
        assertEquals(Cover.ASKING, assist.cover("asking", "What is twelve times twelve?"))
        assertEquals("What is twelve times twelve?", assist.words)
        assertEquals(listOf(Button.DISCARD, Button.UNLOCK), Cover.ASKING.buttons)
        // The answer takes the words' place, with the same two ways on.
        assertEquals(Cover.ANSWER, assist.cover("answer", "144."))
        assertNull(assist.words)
        assertFalse(Cover.ANSWER.words)
        assertEquals(listOf(Button.DISCARD, Button.UNLOCK), Cover.ANSWER.buttons)
    }

    @Test
    fun aQuestionTheServerWillNotAnswerGoesOnToTheUnlock() {
        assist.cover("asking", "Did Zebedee reply?")
        assertEquals(Cover.UNLOCK_TO_SEND, assist.cover("sending", "Did Zebedee reply?"))
        assertEquals("Did Zebedee reply?", assist.words)
    }

    @Test
    fun aQuickAnswerIsReadOnceAGestureAndOnlyWhenAsked() {
        // No gesture, no reading: any page of the origin can send the state.
        assertFalse(assist.reads("answer", true, "144."))
        assist.requested()
        assertFalse(assist.reads("asking", true, "What is twelve times twelve?"))
        assertFalse(assist.reads("sending", true, "Book a table"))
        assertTrue(assist.reads("answer", true, "144."))
        assertFalse(assist.reads("answer", true, "And a second one."))

        // With read-aloud off the answer is shown and not read, and a later one is not read either.
        assist.requested()
        assertFalse(assist.reads("answer", false, "144."))
        assertFalse(assist.reads("answer", true, "144."))

        assist.requested()
        assertFalse(assist.reads("answer", true, " "))
        assist.requested()
        assertFalse(assist.reads("answer", true, null))
    }

    @Test
    fun theServersVoiceMayReadAQuickAnswerOnceAGesture() {
        // No gesture, no playing.
        assertFalse(assist.reads("answer", false, "144.", play = true))
        assertFalse(assist.plays())

        assist.requested()
        // Nothing before the answer is shown.
        assertFalse(assist.plays())
        assertFalse(assist.reads("asking", false, "What is twelve times twelve?", play = true))
        assertFalse(assist.plays())
        assertFalse(assist.reads("answer", false, "144.", play = true))
        assertTrue(assist.plays())
        assertFalse(assist.plays())
        assertFalse(assist.reads("answer", false, "And a second one.", play = true))
        assertFalse(assist.plays())

        // With read-aloud off, or no answer, the page gets no leave.
        assist.requested()
        assertFalse(assist.reads("answer", false, "144."))
        assertFalse(assist.plays())
        assist.requested()
        assertFalse(assist.reads("answer", false, " ", play = true))
        assertFalse(assist.plays())

        // One voice reads it, never both.
        assist.requested()
        assertTrue(assist.reads("answer", true, "144.", play = true))
        assertFalse(assist.plays())
    }

    @Test
    fun speechThatComesAfterTheUserIsDoneIsNotPlayed() {
        assist.requested()
        assist.reads("answer", false, "144.", play = true)
        assist.answerOver()
        assertFalse(assist.plays())
        // Nor is an answer to the gesture before.
        assist.requested()
        assist.reads("answer", false, "144.", play = true)
        assist.requested()
        assertFalse(assist.plays())
    }

    @Test
    fun anAnswerThatNoVoiceReadsSaysSo() {
        fun message(silent: Any?) = org.json.JSONObject().put("text", "144.").also { if (silent != null) it.put("silent", silent) }
        assertTrue(Assist.silent("answer", message("off")))
        // Read-aloud is off, or a voice reads it.
        assertFalse(Assist.silent("answer", message(null)))
        assertFalse(Assist.silent("answer", message(org.json.JSONObject.NULL)))
        assertFalse(Assist.silent("asking", message("off")))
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

        assertTrue(Assist.trusted(roleHeld = true, launcher = "com.android.systemui", launcherIsSystem = true))
        // Another app sending the intent to Joseph by name.
        assertFalse(Assist.trusted(roleHeld = true, launcher = "com.example", launcherIsSystem = false))
        // Joseph is not the assistant: the gesture did not come to it.
        assertFalse(Assist.trusted(roleHeld = false, launcher = "com.android.systemui", launcherIsSystem = true))
        assertFalse(Assist.trusted(roleHeld = true, launcher = null, launcherIsSystem = false))
    }

    @Test
    fun aSystemAppThatIsNotSystemUiIsRefused() {
        // `adb shell am start -a android.intent.action.ASSIST` comes from the
        // shell, which is part of the system image as SystemUI is.
        assertFalse(Assist.trusted(roleHeld = true, launcher = "com.android.shell", launcherIsSystem = true))
        assertFalse(Assist.trusted(roleHeld = true, launcher = "android", launcherIsSystem = true))
        assertFalse(Assist.trusted(roleHeld = true, launcher = "com.google.android.apps.nexuslauncher", launcherIsSystem = true))
        // A package of another name that is not the system's is refused too.
        assertFalse(Assist.trusted(roleHeld = true, launcher = "com.android.systemui", launcherIsSystem = false))
    }

    @Test
    fun theIntentsThatAskForTheAssistantAreLoggedWhetherTakenOrNot() {
        assertTrue(Assist.asksForAssistant("android.intent.action.ASSIST"))
        assertTrue(Assist.asksForAssistant("android.intent.action.VOICE_COMMAND"))
        assertFalse(Assist.asksForAssistant("android.intent.action.MAIN"))
        assertFalse(Assist.asksForAssistant("android.intent.action.SEND"))
        assertFalse(Assist.asksForAssistant(null))
    }

    @Test
    fun thePhoneBuzzesOnceWhenTheGesturesListeningBegins() {
        // Nothing buzzes without a gesture: any page of the server's origin
        // can send "assist-state".
        assertFalse(assist.buzz("listening"))
        assist.requested()
        assertFalse(assist.buzz("transcribing"))
        assertTrue(assist.buzz("listening"))
        assertFalse(assist.buzz("listening"))
        assist.requested()
        assertTrue(assist.buzz("listening"))
    }

    @Test
    fun wordsThatMayNotBeTheUsersAreShownAndNotSent() {
        assertEquals(Cover.UNSURE, assist.cover("unsure", "I have a question."))
        assertEquals("I have a question.", assist.words)
        assertTrue(Cover.UNSURE.words)
        assertEquals(listOf(Button.DISCARD, Button.UNLOCK), Cover.UNSURE.buttons)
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
