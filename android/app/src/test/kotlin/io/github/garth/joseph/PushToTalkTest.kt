package io.github.garth.joseph

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PushToTalkTest {
    private val volumeDown = KeyEvent.KEYCODE_VOLUME_DOWN

    @Test
    fun `the key names match Android's key codes`() {
        assertEquals(KeyEvent.KEYCODE_VOLUME_DOWN, PushToTalk.KEYS["VolumeDown"])
        assertEquals(KeyEvent.KEYCODE_VOLUME_UP, PushToTalk.KEYS["VolumeUp"])
        assertEquals(KeyEvent.KEYCODE_HEADSETHOOK, PushToTalk.KEYS["HeadsetHook"])
    }

    @Test
    fun `until the page chooses a key every key passes`() {
        val ptt = PushToTalk()
        assertNull(ptt.keyCode)
        assertEquals(PushToTalk.Key.PASS, ptt.key(volumeDown, true, 0))
        assertEquals(PushToTalk.Key.PASS, ptt.key(volumeDown, false, 0))
    }

    @Test
    fun `a name the app does not catch is no key`() {
        val ptt = PushToTalk()
        ptt.choose("F13")
        assertNull(ptt.keyCode)
        ptt.choose("Enter")
        assertNull(ptt.keyCode)
    }

    @Test
    fun `holding the chosen key is one down and one up, whatever it repeats`() {
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        assertEquals(PushToTalk.Key.DOWN, ptt.key(volumeDown, true, 0))
        assertEquals(PushToTalk.Key.EAT, ptt.key(volumeDown, true, 1))
        assertEquals(PushToTalk.Key.EAT, ptt.key(volumeDown, true, 2))
        assertEquals(PushToTalk.Key.UP, ptt.key(volumeDown, false, 0))
        // Volume up still changes the volume.
        assertEquals(PushToTalk.Key.PASS, ptt.key(KeyEvent.KEYCODE_VOLUME_UP, true, 0))
    }

    @Test
    fun `an up with no down before it is eaten, not passed on`() {
        // The key went down before the page chose it.
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        assertEquals(PushToTalk.Key.EAT, ptt.key(volumeDown, false, 0))
    }

    @Test
    fun `a repeat whose first press was let go does not press again`() {
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        assertEquals(PushToTalk.Key.DOWN, ptt.key(volumeDown, true, 0))
        assertEquals(listOf("key"), ptt.releaseAll())
        assertEquals(PushToTalk.Key.EAT, ptt.key(volumeDown, true, 3))
        assertEquals(PushToTalk.Key.EAT, ptt.key(volumeDown, false, 0))
    }

    @Test
    fun `losing the window's focus lets go of the key but not a Flic button`() {
        // The notification shade takes the focus and the key's up goes to it.
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        assertEquals(PushToTalk.Key.DOWN, ptt.key(volumeDown, true, 0))
        assertTrue(ptt.press("flic", true))
        assertTrue(ptt.lostFocus())
        assertFalse(ptt.lostFocus())
        // The next press is a press, not taken for the key still held.
        assertEquals(PushToTalk.Key.DOWN, ptt.key(volumeDown, true, 0))
        assertEquals(PushToTalk.Key.UP, ptt.key(volumeDown, false, 0))
        assertEquals(listOf("flic"), ptt.releaseAll())
    }

    @Test
    fun `changing the key while it is held lets it go`() {
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        ptt.key(volumeDown, true, 0)
        assertFalse(ptt.choose("VolumeDown"))
        assertTrue(ptt.choose(null))
        assertEquals(listOf<String>(), ptt.releaseAll())
    }

    @Test
    fun `each source is held on its own, and only a change is told`() {
        val ptt = PushToTalk()
        assertTrue(ptt.press("flic", true))
        assertFalse(ptt.press("flic", true))
        assertTrue(ptt.press("headset", true))
        assertTrue(ptt.press("flic", false))
        assertFalse(ptt.press("flic", false))
        assertEquals(listOf("headset"), ptt.releaseAll())
        assertEquals(listOf<String>(), ptt.releaseAll())
    }

    @Test
    fun `a press of the key names it, so the page can tell an old key's press`() {
        // Review of #229, finding 8: a press of Volume down that reached
        // the page after it chose Volume up started a dictation.
        val ptt = PushToTalk()
        ptt.choose("VolumeDown")
        assertEquals("VolumeDown", ptt.keyName)
        assertEquals(
            mapOf("type" to "ptt", "down" to true, "source" to "key", "key" to "VolumeDown"),
            ptt.message(PushToTalk.KEY_SOURCE, true),
        )
        assertEquals(mapOf("type" to "ptt", "down" to false, "source" to "key"), ptt.message(PushToTalk.KEY_SOURCE, false))
        // Other sources name no key.
        assertEquals(mapOf("type" to "ptt", "down" to true, "source" to "flic"), ptt.message("flic", true))
        ptt.choose("VolumeUp")
        assertEquals("VolumeUp", ptt.message(PushToTalk.KEY_SOURCE, true)["key"])
        ptt.choose("F13")
        assertNull(ptt.keyName)
        assertNull(ptt.message(PushToTalk.KEY_SOURCE, true)["key"])
    }

    @Test
    fun `a new page has chosen nothing and holds nothing`() {
        val ptt = PushToTalk()
        ptt.choose("HeadsetHook")
        ptt.press("flic", true)
        ptt.reset()
        assertNull(ptt.keyCode)
        assertNull(ptt.keyName)
        assertEquals(listOf<String>(), ptt.releaseAll())
    }

    @Test
    fun `a Flic event queued more than 15 seconds before the button was back is stale`() {
        assertFalse(PushToTalk.stale(wasQueued = false, readyAt = 100_000, at = 0))
        assertFalse(PushToTalk.stale(wasQueued = true, readyAt = 15_000, at = 0))
        assertTrue(PushToTalk.stale(wasQueued = true, readyAt = 15_001, at = 0))
    }
}
