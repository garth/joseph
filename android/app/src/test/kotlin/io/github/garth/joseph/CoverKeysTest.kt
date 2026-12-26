package io.github.garth.joseph

import android.view.KeyEvent
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CoverKeysTest {
    @Test
    fun theCoversOwnKeysTheVolumeAndBackArePassedOn() {
        for (code in listOf(
            KeyEvent.KEYCODE_BACK,
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_VOLUME_MUTE,
            KeyEvent.KEYCODE_HEADSETHOOK,
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_MEDIA_STOP,
            KeyEvent.KEYCODE_MEDIA_NEXT,
            KeyEvent.KEYCODE_MEDIA_PREVIOUS,
            KeyEvent.KEYCODE_MEDIA_PLAY,
            KeyEvent.KEYCODE_MEDIA_PAUSE,
            KeyEvent.KEYCODE_DPAD_UP,
            KeyEvent.KEYCODE_DPAD_DOWN,
            KeyEvent.KEYCODE_DPAD_LEFT,
            KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.KEYCODE_DPAD_CENTER,
            KeyEvent.KEYCODE_TAB,
            KeyEvent.KEYCODE_SPACE,
            KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_NUMPAD_ENTER,
        )) assertTrue("$code", CoverKeys.passes(code, 0))
        // Backwards through the buttons.
        assertTrue(CoverKeys.passes(KeyEvent.KEYCODE_TAB, KeyEvent.META_SHIFT_ON or KeyEvent.META_SHIFT_LEFT_ON))
    }

    @Test
    fun nothingThatCouldTypeOrWorkThePageIs() {
        val typing = (KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z) + (KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9)
        val others = listOf(
            KeyEvent.KEYCODE_ESCAPE,
            KeyEvent.KEYCODE_DEL,
            KeyEvent.KEYCODE_FORWARD_DEL,
            KeyEvent.KEYCODE_PAGE_UP,
            KeyEvent.KEYCODE_PAGE_DOWN,
            KeyEvent.KEYCODE_MOVE_HOME,
            KeyEvent.KEYCODE_MOVE_END,
            KeyEvent.KEYCODE_PASTE,
            KeyEvent.KEYCODE_COPY,
            KeyEvent.KEYCODE_MENU,
            KeyEvent.KEYCODE_UNKNOWN,
            KeyEvent.KEYCODE_F5,
        )
        for (code in typing + others) assertFalse("$code", CoverKeys.passes(code, 0))
    }

    @Test
    fun aShortcutIsNotWhateverItsKey() {
        for (meta in listOf(KeyEvent.META_CTRL_ON, KeyEvent.META_ALT_ON, KeyEvent.META_META_ON)) {
            assertFalse(CoverKeys.passes(KeyEvent.KEYCODE_ENTER, meta))
            assertFalse(CoverKeys.passes(KeyEvent.KEYCODE_TAB, meta))
        }
    }
}
