package io.github.garth.joseph

import android.media.AudioManager
import io.github.garth.joseph.Player.Taken
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class PlayerTest {
    private fun wav(
        samples: Int,
        rate: Int = 22_050,
        bits: Int = 16,
        channels: Int = 1,
        format: Int = 1,
        said: Int = samples * 2,
        note: Boolean = false,
    ): ByteArray {
        val file = ByteBuffer.allocate(44 + (if (note) 14 else 0) + samples * 2).order(ByteOrder.LITTLE_ENDIAN)
        file.put("RIFF".toByteArray()).putInt(file.capacity() - 8).put("WAVE".toByteArray())
        file.put("fmt ".toByteArray()).putInt(16).putShort(format.toShort()).putShort(channels.toShort())
        file.putInt(rate).putInt(rate * 2).putShort(2).putShort(bits.toShort())
        if (note) file.put("LIST".toByteArray()).putInt(5).put(ByteArray(6))
        file.put("data".toByteArray()).putInt(said)
        return file.array()
    }

    @Test
    fun theServersSoundIsRead() {
        val sound = Player.Sound.of(wav(100))!!
        assertEquals(22_050, sound.rate)
        assertEquals(44, sound.offset)
        assertEquals(200, sound.length)
        // A part it does not know, of an odd length, is passed over.
        assertEquals(58, Player.Sound.of(wav(100, note = true))!!.offset)
    }

    @Test
    fun aFileThatSaysItIsLongerThanItIsGivesWhatIsThere() {
        assertEquals(200, Player.Sound.of(wav(100, said = -1))!!.length)
        assertEquals(100, Player.Sound.of(wav(100).copyOf(145))!!.length)
    }

    @Test
    fun anythingElseIsNoSound() {
        assertNull(Player.Sound.of(ByteArray(0)))
        assertNull(Player.Sound.of("<!doctype html><title>Log in</title>".toByteArray()))
        assertNull(Player.Sound.of(wav(0)))
        assertNull(Player.Sound.of(wav(100, bits = 8)))
        assertNull(Player.Sound.of(wav(100, channels = 2)))
        assertNull(Player.Sound.of(wav(100, format = 3)))
        assertNull(Player.Sound.of(wav(100, rate = 1)))
        // Cut off anywhere in the header, it is refused and nothing throws.
        for (length in 0 until 44) assertNull(Player.Sound.of(wav(100).copyOf(length)))
        // A part that claims four gigabytes is stepped over, not into.
        val huge = wav(100, note = true)
        ByteBuffer.wrap(huge).order(ByteOrder.LITTLE_ENDIAN).putInt(40, -2)
        assertNull(Player.Sound.of(huge))
    }

    @Test
    fun piecesAreTakenInOrderAndOnce() {
        val pieces = Player.Pieces()
        assertEquals(Taken.YES, pieces.takes(0, 10))
        assertEquals(Taken.REPEATED, pieces.takes(0, 10))
        // A piece with nothing to say never comes.
        assertEquals(Taken.YES, pieces.takes(2, 10))
        assertEquals(Taken.REPEATED, pieces.takes(1, 10))
        assertEquals(Taken.REPEATED, pieces.takes(-1, 10))
    }

    @Test
    fun aPieceBeyondTheBoundsIsTooMuchAndNotPassedOver() {
        assertEquals(Taken.TOO_MUCH, Player.Pieces().takes(0, Player.LONGEST_PIECE + 1))
        val many = Player.Pieces()
        repeat(Player.MOST_PIECES) { assertEquals(Taken.YES, many.takes(it, 1)) }
        assertEquals(Taken.TOO_MUCH, many.takes(Player.MOST_PIECES, 1))
        val heavy = Player.Pieces()
        val fit = (Player.MOST_WAITING / Player.LONGEST_PIECE).toInt()
        repeat(fit) { assertEquals(Taken.YES, heavy.takes(it, Player.LONGEST_PIECE)) }
        assertEquals(Taken.TOO_MUCH, heavy.takes(fit, Player.LONGEST_PIECE))
    }

    @Test
    fun whatHasBeenPlayedNoLongerCountsAgainstALongReply() {
        val long = Player.Pieces()
        repeat(120) {
            assertEquals(Taken.YES, long.takes(it, Player.LONGEST_PIECE))
            if (it >= 2) long.played(Player.LONGEST_PIECE)
        }
    }

    @Test
    fun theLongestThatTheServerPassesOnIsTaken() {
        // Joseph.Speech.most_bytes/0, in Base64.
        assertEquals(Taken.YES, Player.Pieces().takes(0, (6_000_000 + 2) / 3 * 4))
    }

    @Test
    fun aCallOrMusicEndsAReadingAndADirectionDoesNot() {
        assertTrue(Player.stopsFor(AudioManager.AUDIOFOCUS_LOSS))
        assertTrue(Player.stopsFor(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT))
        assertFalse(Player.stopsFor(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK))
        assertFalse(Player.stopsFor(AudioManager.AUDIOFOCUS_GAIN))
    }

    @Test
    fun whatThePageIsTold() {
        val told = Player.heard("r1", 3)
        assertEquals("play-piece", told.getString("type"))
        assertEquals("r1", told.getString("id"))
        assertEquals(3, told.getInt("index"))
    }
}
