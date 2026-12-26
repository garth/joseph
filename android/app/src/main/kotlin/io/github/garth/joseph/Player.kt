package io.github.garth.joseph

import android.content.Context
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.PowerManager
import android.util.Base64
import android.util.Log
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Plays replies read in the server's voice. The page asks the server for
 * the speech, a piece at a time, with its own login, and hands the app each
 * piece (assets/js/server_voice.js has the messages): `play-start` begins a
 * reading, `play` brings a piece as a WAV file in Base64, and `play-end`
 * says that no more come. The app plays them because the WebView's own
 * sound stops with the page when the screen goes off, and over the lock
 * screen the page is covered. It says `play-piece` as each piece begins,
 * so that the page knows how far ahead to ask, and `speech` with "start",
 * "done", "stopped" or "error" as [Speech] does.
 *
 * The sound stays in memory and is never written to a file.
 *
 * It holds the audio focus as Speech does, so music goes quieter while it
 * reads. It stops when something else takes the focus for itself, such as a
 * phone call or music the user starts, and does not begin during a call.
 * MainActivity stops it when headphones are taken out. Android keeps the
 * phone awake while sound plays, and a wake lock does so between two
 * pieces, when the page has the next one to fetch. Android 17 plays it out
 * of sight only while ReadingService runs. What the server could
 * not make comes with `play-end` as text, if the user lets the phone's own
 * voice read it, and goes to `speakRest` once the pieces have been heard.
 *
 * Whether a reading may start with the phone locked is MainActivity's to
 * decide, with LockedReading and Assist.
 */
class Player(
    context: Context,
    private val tell: (JSONObject) -> Unit,
    private val speakRest: (String, List<String>) -> Unit,
) {
    private var current: Reading? = null

    /** Whether a reading is going on, also while it waits for a piece. */
    val reading: Boolean get() = current != null

    private val audio = context.getSystemService(AudioManager::class.java)
    private val attributes = ReadingSound.attributes()
    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        .setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ change -> if (stopsFor(change)) stop() }, main)
        .build()
    private val power = context.getSystemService(PowerManager::class.java)

    /** Begins a reading for the page's `id`, in place of anything being played. */
    fun start(id: String) {
        stop()
        current = Reading(id).also { it.start() }
    }

    /**
     * The next piece of a reading, which is dropped if that reading is over.
     * One that is too much ends the reading with "error" once the pieces
     * before it have been heard, so that no part goes missing unsaid.
     */
    fun play(id: String, index: Int, base64: String) {
        val reading = current?.takeIf { it.id == id } ?: return
        when (reading.pieces.takes(index, base64.length)) {
            Taken.YES -> {}
            Taken.REPEATED -> return
            Taken.TOO_MUCH -> return reading.queue.put(TooMuch)
        }
        val sound = try {
            Sound.of(Base64.decode(base64, Base64.DEFAULT))
        } catch (_: IllegalArgumentException) {
            null
        }
        if (sound == null) finished(reading, "error") else reading.queue.put(Piece(index, sound, base64.length))
    }

    /** No more pieces come. Answers whether that reading is the one going on. */
    fun end(id: String, rest: List<String>): Boolean {
        val reading = current?.takeIf { it.id == id } ?: return false
        reading.queue.put(End(rest))
        return true
    }

    /** Stops at once, and forgets the pieces that wait. */
    fun stop() {
        val was = current ?: return
        finished(was, "stopped")
    }

    private fun finished(reading: Reading, word: String) {
        if (current !== reading) return
        current = null
        reading.halt()
        audio.abandonAudioFocusRequest(focus)
        tell(Speech.state(reading.id, word))
    }

    private fun handOver(reading: Reading, rest: List<String>) {
        if (current !== reading) return
        current = null
        reading.halt()
        audio.abandonAudioFocusRequest(focus)
        speakRest(reading.id, rest)
    }

    // One reading, on a thread of its own: writing sound waits while the
    // track is full.
    private inner class Reading(val id: String) : Thread("joseph-player") {
        val queue = LinkedBlockingQueue<Item>()
        val pieces = Pieces()

        @Volatile
        private var halted = false
        private var track: AudioTrack? = null
        private val awake = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "joseph:reading")
            .apply { setReferenceCounted(false) }

        /** Silences the track at once. The thread, which may be writing to it, then gives it up. */
        fun halt() {
            halted = true
            synchronized(this) {
                if (track?.state == AudioTrack.STATE_INITIALIZED) {
                    track?.pause()
                    track?.flush()
                }
            }
            interrupt()
        }

        override fun run() {
            try {
                read()
            } catch (_: InterruptedException) {
                // Stopped while it waited.
            } catch (failure: RuntimeException) {
                // The phone would not play it. The log gets the kind of failure alone.
                Log.w(LOG, "playing failed: ${failure.javaClass.simpleName}")
                main.post { finished(this, "error") }
            } finally {
                awake.release()
                synchronized(this) {
                    track?.release()
                    track = null
                }
            }
        }

        private fun read() {
            var rate = 0
            var frames = 0L
            while (!halted) {
                // Each piece renews it, and it lapses by itself.
                awake.acquire(WAIT_MS + AWAKE_AFTER_MS)
                when (val item = queue.poll(WAIT_MS, TimeUnit.MILLISECONDS)) {
                    // The page has gone quiet: Android may have stopped it, or the server does not answer.
                    null -> return word("error")
                    is TooMuch -> {
                        if (track != null) drain(frames, rate)
                        return word("error")
                    }
                    is End -> {
                        if (track != null) drain(frames, rate)
                        if (halted) return
                        if (item.rest.isEmpty()) word("done") else main.post { handOver(this, item.rest) }
                        return
                    }
                    is Piece -> {
                        // It no longer waits, and the page may send as much again.
                        main.post { pieces.played(item.length) }
                        val sound = item.sound
                        if (track == null) {
                            rate = sound.rate
                            if (!open(rate)) return word("stopped")
                            main.post { if (current === this) tell(Speech.state(id, "start")) }
                        }
                        // Every piece of one voice has the same rate.
                        if (sound.rate != rate) return word("error")
                        main.post { if (current === this) tell(heard(id, item.index)) }
                        if (!write(sound)) return
                        frames += sound.length / Sound.FRAME
                    }
                }
            }
        }

        /** Starts the track, and answers whether Android let it have the audio focus, which it does not during a call. */
        private fun open(rate: Int): Boolean {
            val format = AudioFormat.Builder()
                .setSampleRate(rate)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .build()
            val least = AudioTrack.getMinBufferSize(rate, format.channelMask, format.encoding)
            val made = AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(maxOf(least, rate * Sound.FRAME * BUFFER_MS / 1_000))
                .build()
            // Android would otherwise wait for a full buffer before each
            // start, so a short sentence would wait for the next one.
            made.setStartThresholdInFrames(maxOf(1, rate * START_MS / 1_000))
            synchronized(this) {
                track = made
                if (halted) return false
                if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false
                made.play()
            }
            return true
        }

        /** Writes a piece, and answers whether the reading goes on. */
        private fun write(sound: Sound): Boolean {
            var at = sound.offset
            val end = sound.offset + sound.length
            while (at < end) {
                if (halted) return false
                val written = track?.write(sound.bytes, at, minOf(WRITE_BYTES, end - at)) ?: return false
                if (written < 0) {
                    word("error")
                    return false
                }
                at += written
            }
            return !halted
        }

        // Waits until all that was written has been heard. The track is not
        // stopped first, because its position then reads 0. One that never
        // gets there is given up a second after it should have.
        private fun drain(frames: Long, rate: Int) {
            val track = track ?: return
            fun heard() = track.playbackHeadPosition.toLong() and 0xffffffffL
            val until = System.nanoTime() + ((frames - heard()) * 1_000 / rate + 1_000) * 1_000_000
            while (!halted && heard() < frames && System.nanoTime() < until) sleep(20)
        }

        private fun word(word: String) {
            main.post { finished(this, word) }
        }
    }

    private sealed interface Item
    private class Piece(val index: Int, val sound: Sound, val length: Int) : Item
    private class End(val rest: List<String>) : Item
    private data object TooMuch : Item

    /** What becomes of a piece: taken, passed over because it or a later one came before, or beyond the bounds. */
    enum class Taken { YES, REPEATED, TOO_MUCH }

    /** Which pieces of a reading are taken: in order, and within bounds on their number and on the size of those that wait. */
    class Pieces {
        private var last = -1
        private var count = 0
        private var waiting = 0L

        /** Whether to take the piece at `index`, of so many Base64 characters. An index may be skipped, never repeated. */
        fun takes(index: Int, length: Int): Taken {
            if (index <= last) return Taken.REPEATED
            if (length > LONGEST_PIECE || count >= MOST_PIECES || waiting + length > MOST_WAITING) return Taken.TOO_MUCH
            last = index
            count += 1
            waiting += length
            return Taken.YES
        }

        /** A piece of so many Base64 characters is being played, and waits no longer. */
        fun played(length: Int) {
            waiting -= length
        }
    }

    /** The samples in a WAV file: 16-bit, one channel, `length` bytes from `offset`. */
    class Sound(val bytes: ByteArray, val rate: Int, val offset: Int, val length: Int) {
        companion object {
            /** The bytes of one sample. */
            const val FRAME = 2

            /** The sound of a WAV file as the server makes them, or null for anything else. */
            fun of(bytes: ByteArray): Sound? {
                val file = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
                fun named(at: Int, name: String) =
                    at + 4 <= bytes.size && String(bytes, at, 4, Charsets.ISO_8859_1) == name
                if (!named(0, "RIFF") || !named(8, "WAVE")) return null
                var rate = 0
                var at = 12L
                while (at + 8 <= bytes.size) {
                    val start = at.toInt()
                    val size = file.getInt(start + 4).toLong() and 0xffffffffL
                    val body = start + 8
                    if (named(start, "fmt ")) {
                        if (size < 16 || body + 16 > bytes.size) return null
                        val pcm = file.getShort(body).toInt() == 1
                        val mono = file.getShort(body + 2).toInt() == 1
                        val bits = file.getShort(body + 14).toInt()
                        rate = file.getInt(body + 4)
                        if (!pcm || !mono || bits != 16 || rate !in 8_000..48_000) return null
                    } else if (named(start, "data")) {
                        val length = minOf(size, (bytes.size - body).toLong()).toInt() / FRAME * FRAME
                        return if (rate == 0 || length == 0) null else Sound(bytes, rate, body, length)
                    }
                    // A part of an odd length is followed by a spare byte.
                    at = body + size + size % 2
                }
                return null
            }
        }
    }

    companion object {
        private const val LOG = "JosephPlayer"

        /** How long a reading waits for its next piece. The page asks again for a while before it gives up. */
        const val WAIT_MS = 30_000L

        /** How long the wake lock outlasts the wait, for the last of the sound. */
        private const val AWAKE_AFTER_MS = 5_000L

        /**
         * Whether a change of the audio focus ends a reading: something else
         * has it for good (music) or for a while (a call). A sound that only
         * wants others quieter, such as a direction, does not.
         */
        fun stopsFor(change: Int): Boolean =
            change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT

        private const val BUFFER_MS = 400
        private const val START_MS = 40
        private const val WRITE_BYTES = 4_096

        /**
         * The longest piece in Base64 characters: two minutes of sound. It
         * is the most Joseph.Speech takes from the speech service, which
         * makes a little less (MOST_BYTES in joseph_speech.py).
         */
        const val LONGEST_PIECE = 8_000_000

        /** The most pieces of one reading, as Speech has. */
        const val MOST_PIECES = Speech.MOST_CHUNKS

        /** The most that may wait to be played, in Base64 characters: over a quarter of an hour. The page sends far less ahead. */
        const val MOST_WAITING = 64_000_000L

        fun heard(id: String, index: Int): JSONObject =
            JSONObject().put("type", "play-piece").put("id", id).put("index", index)
    }
}
