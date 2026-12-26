// The server's voice: speech Joseph.Speech makes with Piper, fetched and
// played a piece at a time. It is one of the voices in read_aloud.js,
// which decides what is read and when.
//
// A reading is a list of pieces of text. Each is a POST /speech, whose
// answer is a WAV file. The first piece is short, about a sentence, so
// that the sound starts soon. The next ones are asked for while the ones
// before them play, never more than LOOK_AHEAD ahead of what is heard, so
// a long reply that is stopped has not all been made. Stopping also gives
// up the requests still out.
//
// Two players can play the pieces:
//
//   * browserPlayer, with Web Audio, which joins the pieces with no gap.
//     Browsers allow a page to make sound only once the user has touched
//     it, so a tap or a key while read-aloud is on wakes the player, and
//     a reading held back by the browser says so.
//   * appPlayer, which hands the pieces to the Android app from
//     APP_PLAY_SINCE on. The app plays them (Player.kt), because it knows
//     whether the phone is locked and what may be heard then. An older app
//     cannot, and is told nothing: the page does not play the sound itself
//     there, since the rules for a locked phone would not hold.
//
// If the server cannot make a piece, what came before it is played and
// the reading ends with a notice. The words are never handed to the
// device's own voice unless the user has turned that on in the settings.
//
// The messages with the app (android.js lists the others):
//
//   page -> app   {type: "play-start", id}
//                                       a reading begins. The app answers
//                                       `speech` with "stopped" at once if
//                                       the phone is locked and this may
//                                       not be heard
//   page -> app   {type: "play", id, index, audio}
//                                       the next piece, a WAV file in Base64
//   page -> app   {type: "play-end", id, failed, rest}
//                                       no more pieces come. `failed` is
//                                       true if the server could not make
//                                       them all, and `rest` has the pieces
//                                       of text left for the phone's own
//                                       voice, where the user allows that
//   app -> page   {type: "play-piece", id, index}
//                                       that piece begins to be heard
//   app -> page   {type: "speech", id, state}
//                                       "start", "done", "stopped" or
//                                       "error", as in read_aloud.js
//   page -> app   {type: "speak-stop"}  stop, as in read_aloud.js
//
// The reader, the pieces and the WAV parser are tested in node, in
// assets/test/server_voice.test.mjs, and the players in a browser, in
// assets/test/server_voice_dom.test.mjs.

import {onApp, tellApp} from "./android.js"
import {micHeld} from "./mic_hold.js"

// The first version of the Android app that plays the server's voice.
export const APP_PLAY_SINCE = [0, 6, 0]

// How many pieces may be asked for beyond the one being heard, and how
// many requests may be out at once. The server allows a device two
// (Joseph.Speech.Limiter).
export const LOOK_AHEAD = 3
export const AT_ONCE = 2

// The first piece has at least so many characters, if the reply does, and
// the second at most so many.
export const FIRST_AT_LEAST = 25
export const SECOND_AT_MOST = 160

// How long to wait before asking again, in milliseconds: after a failure
// that may pass, and after a refusal because the server is busy. A reading
// that was just stopped may have two long pieces still being made, and the
// next reading waits for those. REQUEST_MS is how long one request may take.
export const RETRIES = [400, 900]
export const BUSY_RETRIES = [250, 500, 1000, 1500, 2500, 4000]
export const REQUEST_MS = 20_000

// How long the browser's player stays awake with nothing to play, in
// milliseconds. Awake, it keeps the device's sound output open.
export const IDLE_MS = 10_000

// How long a browser may hold back the sound before the user is told, and
// before the reading is given up, in milliseconds.
export const BLOCKED_MS = 1_500
export const GIVE_UP_MS = 30_000

// Whether the server has a voice, which it says in the page's head.
export function serverSpeaks(doc = typeof document === "undefined" ? null : document) {
  return Boolean(doc && doc.querySelector && doc.querySelector("meta[name='joseph-speech']"))
}

export function browserPlays(win = typeof window === "undefined" ? null : window) {
  return Boolean(win && (win.AudioContext || win.webkitAudioContext))
}

// The text's sentences, where one plainly begins after another: "e.g. a
// file" stays whole.
const sentencesOf = text => text.split(/(?<=[.!?…]["')\]]?)\s+(?=[\p{Lu}\p{N}"'([])/u)

// The chunks of speech_text.js with the first broken up: a short piece
// that can be heard soon, then one the server can make while that plays.
export function piecesOf(chunks) {
  if (chunks.length === 0) return []
  const parts = sentencesOf(chunks[0])
  const taken = most => {
    let piece = parts.shift() ?? ""
    while (parts.length > 0 && most(piece, parts[0])) piece += ` ${parts.shift()}`
    return piece
  }
  const first = taken(piece => piece.length < FIRST_AT_LEAST)
  const second = taken((piece, next) => piece.length + 1 + next.length <= SECOND_AT_MOST)
  return [first, second, parts.join(" "), ...chunks.slice(1)].filter(piece => piece !== "")
}

// The samples of a WAV file as the server makes it (16-bit, one channel),
// as {rate, samples}, or null if it is anything else.
export function readWav(buffer) {
  const view = new DataView(buffer)
  const word = at => String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3))
  if (view.byteLength < 12 || word(0) !== "RIFF" || word(8) !== "WAVE") return null
  let rate = null
  for (let at = 12; at + 8 <= view.byteLength; ) {
    const size = view.getUint32(at + 4, true)
    const body = at + 8
    if (word(at) === "fmt ") {
      if (size < 16 || body + 16 > view.byteLength) return null
      const plain = view.getUint16(body, true) === 1 && view.getUint16(body + 2, true) === 1 && view.getUint16(body + 14, true) === 16
      if (!plain) return null
      rate = view.getUint32(body + 4, true)
    } else if (word(at) === "data") {
      if (!rate) return null
      const count = Math.floor(Math.min(size, view.byteLength - body) / 2)
      const samples = new Float32Array(count)
      for (let i = 0; i < count; i++) samples[i] = view.getInt16(body + i * 2, true) / 32768
      return {rate, samples}
    }
    at = body + size + (size % 2)
  }
  return null
}

// What went wrong with a request: "off" (the server has no voice now),
// "long" (the words take too long to say), "failed" or "stopped".
class SpeechError extends Error {
  constructor(reason) {
    super(reason)
    this.reason = reason
  }
}

const wait = (ms, signal) =>
  new Promise((resolve, reject) => {
    const timer = setTimeout(resolve, ms)
    signal.addEventListener("abort", () => {
      clearTimeout(timer)
      reject(new SpeechError("stopped"))
    })
  })

// Asks the server for the speech of `text`. Resolves to the WAV file's
// bytes, or to null when the piece has nothing in it to say, such as a
// picture character alone.
export async function askSpeech(text, signal, {fetcher = (...args) => fetch(...args), retries = RETRIES, busyRetries = BUSY_RETRIES} = {}) {
  const token = document.querySelector("meta[name='csrf-token']")?.getAttribute("content") ?? ""
  let failures = 0
  let refusals = 0
  for (;;) {
    let reason = "failed"
    let busy = false
    try {
      const response = await fetcher("/speech", {
        method: "POST",
        headers: {"content-type": "application/json", "x-csrf-token": token},
        body: JSON.stringify({text}),
        cache: "no-store",
        signal: AbortSignal.any ? AbortSignal.any([signal, AbortSignal.timeout(REQUEST_MS)]) : signal,
      })
      // A device that is logged out is sent to the login page, which is
      // an answer too and has no sound in it.
      const type = response.headers.get("content-type") ?? ""
      if (response.ok && type.startsWith("audio/wav")) return await response.arrayBuffer()
      if (response.status === 400) return null
      const said = type.includes("json") ? await response.json() : {}
      if (said.error === "off") reason = "off"
      if (response.status === 413) reason = "long"
      busy = response.status === 429
      const passing = busy || (response.status >= 500 && reason !== "off")
      if (!passing) throw new SpeechError(reason)
    } catch (error) {
      if (signal.aborted) throw new SpeechError("stopped")
      if (error instanceof SpeechError) throw error
      // The user has waited long enough already.
      if (error.name === "TimeoutError") throw new SpeechError("failed")
    }
    const ms = busy ? busyRetries[refusals++] : retries[failures++]
    if (ms === undefined) throw new SpeechError(reason)
    await wait(ms, signal)
  }
}

// Reads one item at a time. It is given:
//
//   player()        the player to use
//   ask             askSpeech, or a test's stand-in
//   ended(id)       called once when the reading `id` has finished, failed
//                   or been stopped by the app
//   notify(reason)  something went wrong the user should hear of: "failed",
//                   "off", "long", "unplayable", "blocked" (the browser holds the
//                   sound back), or "device" (the device's own voice reads
//                   the rest). `begun` says whether some of it was read.
//   deviceVoice()   whether the device's own voice may read the rest
//   ahead()         how many pieces may be asked for beyond the one heard.
//                   A page out of sight asks for all of them, since the
//                   system may stop it at any moment and the sound goes on
//                   in the app.
export function serverReader({
  player,
  ask = askSpeech,
  ended,
  notify,
  deviceVoice = () => false,
  ahead = () => (typeof document !== "undefined" && document.visibilityState === "hidden" ? Infinity : LOOK_AHEAD),
}) {
  let run = null

  const finish = mine => {
    if (run !== mine) return
    run = null
    mine.abort.abort()
    ended(mine.id)
  }

  // Hands over the pieces that are here, in order, and closes the reading
  // after the last, or where one could not be made.
  const give = mine => {
    while (run === mine && mine.ready.has(mine.given)) {
      const wav = mine.ready.get(mine.given)
      mine.ready.delete(mine.given)
      if (wav) {
        mine.begun = true
        mine.player.play(mine.given, wav)
      } else {
        // Nothing to say in this one: it counts as heard once reached.
        mine.heard = Math.max(mine.heard, mine.given)
      }
      mine.given++
    }
    if (run !== mine || mine.closed) return
    if (mine.failure && mine.given === mine.failure.index) {
      mine.closed = true
      const rest = deviceVoice() ? mine.pieces.slice(mine.given) : null
      notify(rest ? "device" : mine.failure.reason, {begun: mine.begun})
      mine.player.end(rest ? {rest} : {failed: true})
    } else if (mine.given === mine.pieces.length) {
      mine.closed = true
      mine.player.end({})
    }
  }

  const more = mine => {
    // The first piece has the server to itself, since the user waits for it.
    const atOnce = mine.arrived ? AT_ONCE : 1
    while (
      run === mine &&
      !mine.failure &&
      mine.out < atOnce &&
      mine.next < mine.pieces.length &&
      mine.next <= mine.heard + ahead()
    ) {
      const index = mine.next++
      mine.out++
      ask(mine.pieces[index], mine.abort.signal).then(
        wav => {
          mine.out--
          mine.arrived = true
          mine.ready.set(index, wav)
        },
        error => {
          mine.out--
          if (!mine.failure || index < mine.failure.index) mine.failure = {index, reason: error.reason ?? "failed"}
        },
      ).then(() => {
        if (run !== mine) return
        give(mine)
        more(mine)
      })
    }
  }

  return {
    read({id, chunks}) {
      this.stop()
      const mine = {
        id,
        pieces: piecesOf(chunks),
        player: player(),
        abort: new AbortController(),
        ready: new Map(),
        next: 0,
        out: 0,
        given: 0,
        heard: 0,
        arrived: false,
        begun: false,
        closed: false,
        failure: null,
      }
      run = mine
      mine.player.start(id, {
        heard(index) {
          if (run !== mine) return
          mine.heard = Math.max(mine.heard, index)
          more(mine)
        },
        done: () => finish(mine),
        failed(reason) {
          if (run !== mine) return
          notify(reason, {begun: mine.begun})
          finish(mine)
        },
        notify: reason => run === mine && notify(reason, {begun: mine.begun}),
      })
      more(mine)
    },

    // Stops at once, and gives up what was asked for.
    stop() {
      const mine = run
      run = null
      if (!mine) return
      mine.abort.abort()
      mine.player.stop()
    },
  }
}

// Plays with Web Audio. `speakRest(item, done)` has the browser's own voice
// read what the server could not make, and `silenceRest()` stops that.
export function browserPlayer({win = window, speakRest, silenceRest} = {}) {
  let context = null
  let playing = null
  // Whether the user has touched the page since it had a player, after
  // which browsers let it start again by itself.
  let allowed = false
  let idle = null

  const audio = () => {
    if (!context) {
      context = new (win.AudioContext || win.webkitAudioContext)()
      context.addEventListener("statechange", watch)
    }
    return context
  }

  // Resuming is refused, or never answered, until the user touches the page.
  const wake = () => {
    win.clearTimeout(idle)
    if (audio().state !== "running") context.resume().catch(() => {})
    if (!playing) rest()
  }

  const rest = () => {
    win.clearTimeout(idle)
    idle = win.setTimeout(() => {
      if (!playing && context.state === "running") context.suspend().catch(() => {})
    }, IDLE_MS)
  }

  // While it reads, an iPhone is told that the page plays sound, so its
  // silent switch does not mute a reply. That would end a microphone's
  // stream, so it is left alone while one is held, when the switch mutes
  // nothing anyway, and is put back before the microphone is opened.
  const session = type => {
    try {
      if (type === "playback" && micHeld()) return
      if (win.navigator.audioSession) win.navigator.audioSession.type = type
    } catch (_error) {}
  }

  const free = mine => {
    win.clearTimeout(mine.told)
    win.clearTimeout(mine.over)
    mine.told = mine.over = null
  }

  // The browser holds the sound back, or has stopped it for a phone call:
  // the user is told, and after a while the reading is given up, so that
  // it does not start out of nowhere much later.
  function watch() {
    if (context.state === "running") allowed = true
    const mine = playing
    if (!mine) return
    if (context.state === "running") return free(mine)
    mine.told ??= win.setTimeout(() => mine.events.notify("blocked"), BLOCKED_MS)
    mine.over ??= win.setTimeout(() => {
      if (playing !== mine) return
      halt()
      mine.events.done()
    }, GIVE_UP_MS)
  }

  const halt = () => {
    const mine = playing
    playing = null
    if (!mine) return
    free(mine)
    for (const source of mine.sources) {
      source.onended = null
      try {
        source.stop()
      } catch (_error) {}
      source.disconnect()
    }
    session("auto")
    rest()
  }

  // Everything handed over has been heard, and no more comes.
  const settle = mine => {
    if (playing !== mine || !mine.end || mine.sources.size > 0) return
    halt()
    if (mine.end.rest) speakRest({id: mine.id, chunks: mine.end.rest}, mine.events.done)
    else mine.events.done()
  }

  return {
    // Called on a tap or a key, so that sound is allowed when a reply comes.
    touched() {
      if (!allowed || playing) wake()
    },

    start(id, events) {
      halt()
      session("playback")
      playing = {id, events, sources: new Set(), until: 0, end: null, told: null, over: null}
      wake()
      watch()
    },

    play(index, wav) {
      const mine = playing
      if (!mine) return
      const sound = readWav(wav)
      if (!sound || sound.samples.length === 0) {
        halt()
        return mine.events.failed("unplayable")
      }
      // The microphone's stream may have been let go since the start.
      session("playback")
      const buffer = context.createBuffer(1, sound.samples.length, sound.rate)
      buffer.copyToChannel(sound.samples, 0)
      const source = context.createBufferSource()
      source.buffer = buffer
      source.connect(context.destination)
      const at = Math.max(context.currentTime + 0.02, mine.until)
      mine.until = at + buffer.duration
      mine.sources.add(source)
      source.onended = () => {
        mine.sources.delete(source)
        source.disconnect()
        if (playing !== mine) return
        // The next one, if it is here, has begun.
        mine.events.heard(index + 1)
        settle(mine)
      }
      source.start(at)
    },

    end(end) {
      if (!playing) return
      playing.end = end
      settle(playing)
    },

    stop() {
      halt()
      silenceRest()
    },
  }
}

const base64 = buffer => {
  const bytes = new Uint8Array(buffer)
  if (bytes.toBase64) return bytes.toBase64()
  let text = ""
  for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(text)
}

// Has the Android app play. It remembers one reading, so each reader needs
// a player of its own: a reading that takes another's place in the app is
// then heard to have ended, from the app's "stopped".
export function appPlayer() {
  let playing = null

  const forget = () => {
    const mine = playing
    playing = null
    mine?.unlisten.forEach(stop => stop())
    return mine
  }

  return {
    start(id, events) {
      forget()
      playing = {
        id,
        unlisten: [
          onApp("play-piece", message => message.id === id && events.heard(message.index)),
          onApp("speech", message => {
            if (message.id !== id || message.state === "start") return
            forget()
            if (message.state === "error") events.failed("unplayable")
            else events.done()
          }),
        ],
      }
      tellApp({type: "play-start", id})
    },

    play(index, wav) {
      if (playing) tellApp({type: "play", id: playing.id, index, audio: base64(wav)})
    },

    end(end) {
      if (playing) tellApp({type: "play-end", id: playing.id, ...end})
    },

    stop() {
      if (forget()) tellApp({type: "speak-stop"})
    },
  }
}
