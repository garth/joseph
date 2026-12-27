package io.github.garth.joseph

import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import org.json.JSONObject

/**
 * Reading Joseph's replies aloud for the page (issue #52), with the phone's
 * own TextToSpeech: the engine the user chose in Android's settings (Speech
 * Services by Google on a Pixel), in its default voice and language. The
 * page picks what to read and splits it into pieces (assets/js/read_aloud.js
 * and speech_text.js), and sends them as `speak`. The app says `speech`
 * with "start", "done", "stopped" or "error", and answers `speech-info`
 * with the engine's name and voice for the settings.
 *
 * While it reads it holds the audio focus for a moment, so that music
 * playing goes quieter, and gives it back at the end. TextToSpeech itself
 * goes on with the screen off, and is heard there while ReadingService
 * runs; MainActivity stops it then, unless it is the reply to the assistant
 * gesture.
 *
 * The engine starts the first time it is needed, which takes a moment, and
 * what was asked for meanwhile waits for it ([Waiting]): the latest reading
 * and a question about the voice. A stop meanwhile forgets the reading, so
 * nothing asked for on one page is read later on another.
 *
 * Whether it may read at all with the phone locked is MainActivity's to
 * decide, with LockedReading.
 */
class Speech(private val context: Context, private val tell: (JSONObject) -> Unit) : TextToSpeech.OnInitListener {
    private var engine: TextToSpeech? = null
    private var ready: Boolean? = null
    private val waiting = Waiting()

    /** The page's id for what is being read. */
    private var current: String? = null

    /** Whether a reading is going on, or waits for the engine to start. */
    val reading: Boolean get() = current != null || waiting.reads

    private val audio = context.getSystemService(AudioManager::class.java)
    private val attributes = ReadingSound.attributes()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
        .setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener { change -> if (Player.stopsFor(change)) stop() }
        .build()

    /** Reads `chunks` for the page's `id`, in place of anything being read. */
    fun speak(id: String, chunks: List<String>) {
        if (ready == null) {
            waiting.speak(id, chunks)?.let { tell(state(it, "stopped")) }
            return startEngine()
        }
        read(id, chunks)
    }

    private fun read(id: String, chunks: List<String>) {
        val tts = engine ?: return tell(state(id, "error"))
        if (ready != true || chunks.isEmpty()) return tell(state(id, "error"))
        current?.let { tell(state(it, "stopped")) }
        current = id
        // Refused during a call.
        if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return stop()
        tts.setAudioAttributes(attributes)
        val queued = queue(chunks) { chunk, index ->
            val mode = if (index == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
            tts.speak(chunk, mode, null, utterance(id, index, chunks.size))
        }
        // The engine refused a piece: what was queued is dropped, and the
        // page hears of it now, since no callback will come for it.
        if (!queued) {
            current = null
            tts.stop()
            audio.abandonAudioFocusRequest(focus)
            tell(state(id, "error"))
        }
    }

    /** Stops reading, and forgets the rest, and what waits for the engine. */
    fun stop() {
        waiting.stop()?.let { tell(state(it, "stopped")) }
        val was = current ?: return
        current = null
        engine?.stop()
        audio.abandonAudioFocusRequest(focus)
        tell(state(was, "stopped"))
    }

    /** Tells the page which engine and voice read, starting the engine to find out. */
    fun info() {
        if (ready == null) {
            waiting.info()
            return startEngine()
        }
        tellInfo()
    }

    private fun tellInfo() {
        val tts = engine
        val name = tts?.defaultEngine?.let { label(it) }
        val voice = if (ready == true) tts?.voice?.name else null
        tell(
            JSONObject()
                .put("type", "speech-info")
                .put("ready", ready == true)
                .put("engine", name ?: JSONObject.NULL)
                .put("voice", voice ?: JSONObject.NULL)
        )
    }

    fun shutdown() {
        stop()
        waiting.take()
        engine?.shutdown()
        engine = null
        ready = null
    }

    // Android may answer on a thread of its own, so what follows runs on
    // the main thread, where the page's requests are dealt with.
    override fun onInit(status: Int) = Main.post {
        // Shut down meanwhile.
        if (engine == null) return@post
        ready = status == TextToSpeech.SUCCESS
        val (reading, info) = waiting.take()
        if (info) tellInfo()
        reading?.let { (id, chunks) -> read(id, chunks) }
    }

    private fun startEngine() {
        if (engine == null) {
            engine = TextToSpeech(context, this).apply { setOnUtteranceProgressListener(Progress()) }
        }
    }

    /**
     * What waits for the engine to start: the latest reading the page asked
     * for, and whether it asked about the voice. A reading asked for
     * meanwhile replaces the one before, and a stop forgets it; each answers
     * the id of the reading dropped, which the page is told was stopped.
     */
    class Waiting {
        private var reading: Pair<String, List<String>>? = null
        private var info = false

        val reads: Boolean get() = reading != null

        fun speak(id: String, chunks: List<String>): String? {
            val was = reading?.first
            reading = id to chunks
            return was
        }

        fun info() {
            info = true
        }

        fun stop(): String? {
            val was = reading?.first
            reading = null
            return was
        }

        /** What waited, now taken. */
        fun take(): Pair<Pair<String, List<String>>?, Boolean> {
            val taken = reading to info
            reading = null
            info = false
            return taken
        }
    }

    private fun label(engine: String): String? = try {
        val info = context.packageManager.getApplicationInfo(engine, 0)
        context.packageManager.getApplicationLabel(info).toString()
    } catch (_: PackageManager.NameNotFoundException) {
        null
    }

    // The engine's callbacks come on a thread of its own.
    private inner class Progress : UtteranceProgressListener() {
        override fun onStart(utteranceId: String) {
            val (id, index, _) = parse(utteranceId) ?: return
            if (index == 0) answer(id, "start")
        }

        override fun onDone(utteranceId: String) {
            val (id, index, count) = parse(utteranceId) ?: return
            if (index == count - 1) finished(id, "done")
        }

        @Deprecated("Android still calls it for engines that give no error code")
        override fun onError(utteranceId: String) = onError(utteranceId, TextToSpeech.ERROR)

        override fun onError(utteranceId: String, errorCode: Int) {
            val (id, _, _) = parse(utteranceId) ?: return
            finished(id, "error")
        }
    }

    private fun answer(id: String, word: String) = Main.post { if (current == id) tell(state(id, word)) }

    private fun finished(id: String, word: String) = Main.post {
        if (current != id) return@post
        current = null
        engine?.stop()
        audio.abandonAudioFocusRequest(focus)
        tell(state(id, word))
    }

    private object Main {
        private val handler = android.os.Handler(android.os.Looper.getMainLooper())

        fun post(then: () -> Unit) {
            handler.post(then)
        }
    }

    companion object {
        /** What TextToSpeech.speak answers for a piece it refuses. */
        const val ERROR = TextToSpeech.ERROR

        /**
         * Queues `chunks` with `speak`, which answers as TextToSpeech.speak
         * does, and stops at the first it refuses. Answers whether all were
         * queued.
         */
        fun queue(chunks: List<String>, speak: (String, Int) -> Int): Boolean {
            chunks.forEachIndexed { index, chunk -> if (speak(chunk, index) == ERROR) return false }
            return true
        }

        /** The most pieces one `speak` may have, and the longest piece. */
        const val MOST_CHUNKS = 200
        const val LONGEST_CHUNK = 1_000

        /** The engine's name for one piece: the page's id, its place and how many there are. */
        fun utterance(id: String, index: Int, count: Int) = "$id|$index|$count"

        /** The page's id, the piece's place and the count, from [utterance]. */
        fun parse(utterance: String): Triple<String, Int, Int>? {
            val parts = utterance.split('|')
            if (parts.size != 3) return null
            val index = parts[1].toIntOrNull() ?: return null
            val count = parts[2].toIntOrNull() ?: return null
            if (index !in 0 until count) return null
            return Triple(parts[0], index, count)
        }

        /** The page's pieces as the app will read them: none empty, none too long, not too many. */
        fun pieces(chunks: List<Any?>): List<String> = chunks
            .mapNotNull { (it as? String)?.trim()?.take(LONGEST_CHUNK) }
            .filter { it.isNotEmpty() }
            .take(MOST_CHUNKS)

        /** The page's id for a reading: short, and with no separator in it. */
        fun safeId(id: String?): String? = id?.takeIf { it.isNotEmpty() && it.length <= 64 && '|' !in it }

        fun state(id: String, word: String): JSONObject =
            JSONObject().put("type", "speech").put("id", id).put("state", word)
    }
}
