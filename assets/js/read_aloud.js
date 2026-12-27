// Reading Joseph's replies aloud (issue #52). It is a setting of each
// device, kept in the browser's local storage and off until the user turns
// it on in the settings (the ReadAloudSetting hook). While it is on, each
// new message from Joseph that the conversation shows is read aloud, in
// the order they come, by speech_text.js's rules: no code blocks and no
// addresses.
//
// The voice is made on the server, so it is the same on every device
// (server_voice.js). The device's own voice reads only if the user has
// said that it may (DEVICE_VOICE, off by default), and then only where the
// server's cannot: the server has none set up, it could not make the
// speech, or the Android app is too old to play it. That voice is
//
//   * in the Android app from APP_SPEECH_SINCE on, the phone's
//     TextToSpeech, which the app drives (Speech.kt);
//   * anywhere else, the browser's speechSynthesis, with a voice for the
//     page's language that the device has itself where there is one
//     (pickVoice).
//
// It is off by default because such a voice may send the words to the
// company that makes it. With no voice to read, or when a reading fails,
// a notice by the message box says so.
//
// Each of those is a voice in `voices`, behind one small interface, and
// the speaker knows nothing else about them. In the Android app, whichever
// voice reads, the app stops it when the screen goes off, unless it is the
// reply to the gesture.
//
// What starts it: the ReadAloud hook, on #read-aloud by the dashboard's
// message box, watches #messages. A message counts as new when its
// number is above every one the list had when the page was drawn, so
// messages the list shows again (a change of topic, the earlier ones
// loaded, a reconnection that draws the list again) are not read, and a
// change of view (data-filter) reads nothing of what it brings and stops
// what was being read, with what waited after it. Once three are waiting
// only the newest three are kept. Of several tabs open in one browser, one
// reads each message (one_tab.js).
//
// What stops it: the "Stop reading" button the hook shows while it reads,
// Escape, the microphone opening (a dictation, a push-to-talk press or the
// assistant gesture: the Dictation hook says so with a joseph:dictation
// event), and leaving the page. A dictation holds back what arrives while
// it lasts, and reading starts again once it has ended.
//
// The messages with the app for the phone's own voice (server_voice.js
// lists those for the server's, and android.js the others):
//
//   page -> app   {type: "speak", id, chunks}
//                                       read these pieces of text, in order
//   page -> app   {type: "speak-stop"}  stop reading and forget the rest.
//                                       With due: true the user stopped it,
//                                       and the reply to the assistant
//                                       gesture that is still to come is
//                                       not waited for either
//   app -> page   {type: "speech", id, state}
//                                       "start", "done" (all of it read),
//                                       "stopped" or "error"
//   page -> app   {type: "speech-info"}
//   app -> page   {type: "speech-info", engine, voice, ready}
//                                       the TextToSpeech engine's name and
//                                       voice, for the settings
//
// The pure parts (pickVoice, newMessages, engine) are tested in node, in
// assets/test/read_aloud.test.mjs, and the rest in a browser, in
// assets/test/read_aloud_dom.test.mjs.

import {appSince, inApp, onApp, tellApp} from "./android.js"
import {claim, nameOf, patience, sharesReading} from "./one_tab.js"
import {APP_PLAY_SINCE, appPlayer, browserPlayer, browserPlays, serverReader, serverSpeaks} from "./server_voice.js"
import {chunks, speechOf} from "./speech_text.js"
import {screenReason, READ_ALOUD} from "./wake_lock.js"

export const SETTING = "joseph:read-aloud"
// Whether the device's own voice may read where the server's cannot.
export const DEVICE_VOICE = "joseph:read-aloud-device-voice"
// The first version of the Android app that speaks for the page.
export const APP_SPEECH_SINCE = [0, 4, 1]
// The most messages kept waiting to be read.
export const QUEUE = 3
// How long a notice stays, in milliseconds, if no reading begins sooner.
export const NOTICE_MS = 8_000

function stored(name) {
  try {
    return window.localStorage.getItem(name) === "on"
  } catch (_error) {
    return false
  }
}

function store(name, on) {
  try {
    if (on) window.localStorage.setItem(name, "on")
    else window.localStorage.removeItem(name)
  } catch (_error) {}
}

export const readAloudOn = () => stored(SETTING)

export function setReadAloud(on) {
  store(SETTING, on)
  if (!on) userStops()
}

// The user wants no more read, as against a reading that gives way to
// something. Only then does the app give up its wait for the gesture's
// reply, which it keeps itself able to play with the screen off.
function userStops() {
  speaker.stop()
  tellApp({type: "speak-stop", due: true})
}

export const deviceVoiceOn = () => stored(DEVICE_VOICE)

// Turned off, it stops a reading the device's voice may be doing.
export function setDeviceVoice(on) {
  store(DEVICE_VOICE, on)
  if (!on) speaker.stop()
}

const agentOf = () => (typeof navigator === "undefined" ? "" : navigator.userAgent)

// Which voice reads: "server", "app", "browser" or null for none.
export function engine(agent = agentOf(), {server = serverSpeaks(), device = deviceVoiceOn()} = {}) {
  if (server && (inApp(agent) ? appSince(APP_PLAY_SINCE, agent) : browserPlays())) return "server"
  return device ? deviceEngine(agent) : null
}

// Why no voice reads: "update" (the app cannot play the server's voice),
// "off" (the server has none, and the device has one the user may turn on)
// or "none".
export function whyNot(agent = agentOf(), {server = serverSpeaks()} = {}) {
  if (server) return inApp(agent) ? "update" : "none"
  return deviceEngine(agent) ? "off" : "none"
}

// The device's own voice: "app", "browser" or null for none.
export function deviceEngine(agent = agentOf()) {
  if (appSince(APP_SPEECH_SINCE, agent)) return "app"
  if (typeof window !== "undefined" && window.speechSynthesis && window.SpeechSynthesisUtterance) return "browser"
  return null
}

// The browser's voice for `lang` (such as "en-GB"): one for that very
// language that the device has itself, then one that goes to a service,
// then one for the same language in another country, then the browser's
// default. Answers null when there are no voices, and the browser then
// uses its own default.
export function pickVoice(voices, lang) {
  if (!voices || voices.length === 0) return null
  const wanted = (lang || "en").toLowerCase().replace("_", "-")
  const base = wanted.split("-")[0]
  const langOf = voice => (voice.lang || "").toLowerCase().replace("_", "-")
  const exact = voices.filter(v => langOf(v) === wanted)
  const near = voices.filter(v => langOf(v).split("-")[0] === base)
  return (
    exact.find(v => v.localService) ||
    exact[0] ||
    near.find(v => v.localService && v.default) ||
    near.find(v => v.localService) ||
    near[0] ||
    voices.find(v => v.default) ||
    null
  )
}

// Of the ids of the items the list has (in order), the messages above
// `highest` that are Joseph's, as {seq, el}. `items` are elements, or
// anything with id, dataset and querySelector.
export function newMessages(items, highest) {
  const found = []
  for (const item of items) {
    const match = /^messages-(\d+)$/.exec(item.id || "")
    if (!match) continue
    const seq = Number(match[1])
    if (seq <= highest) continue
    // The user's own messages are marked data-own; a line across the
    // conversation has no text of Joseph's.
    if (item.hasAttribute && item.hasAttribute("data-own")) continue
    const text = item.querySelector && item.querySelector(".markdown")
    if (!text) continue
    found.push({seq, el: text})
  }
  return found.sort((a, b) => a.seq - b.seq)
}

// The highest message number among `items`.
export function highestOf(items, start = 0) {
  let highest = start
  for (const item of items) {
    const match = /^messages-(\d+)$/.exec(item.id || "")
    if (match) highest = Math.max(highest, Number(match[1]))
  }
  return highest
}

// The voices that can read. Each has:
//
//   kind          its name, as engine() gives it
//   speak(item)   read item.chunks, in order, in place of anything it was
//                 reading, and call speaker.ended(item.id) once all of it
//                 has been read or it has failed
//   stop()        stop at once and forget the rest
export const voices = {
  app: {
    kind: "app",
    speak(item) {
      tellApp({type: "speak", id: item.id, chunks: item.chunks})
    },
    stop() {
      tellApp({type: "speak-stop"})
    },
  },
  browser: {
    kind: "browser",
    speak(item) {
      browserSpeak(item, () => speaker.ended(item.id))
    },
    stop() {
      if (typeof window !== "undefined" && window.speechSynthesis) window.speechSynthesis.cancel()
    },
  },
  server: {
    kind: "server",
    speak(item) {
      replies.read(item)
    },
    stop() {
      replies.stop()
    },
  },
}

// What plays the server's voice here: the app, or the browser.
let players = null

function player() {
  players ??= {
    app: appPlayer(),
    browser: browserPlayer({speakRest: browserSpeak, silenceRest: () => voices.browser.stop()}),
  }
  return inApp() ? players.app : players.browser
}

const deviceMayRead = () => deviceVoiceOn() && deviceEngine() !== null

const replies = serverReader({
  player,
  ended: id => speaker.ended(id),
  notify: (reason, {begun}) => notice(noticeText(reason, begun)),
  deviceVoice: deviceMayRead,
})

// What a notice says of a reading that went wrong (server_voice.js), or of
// one that no voice could do (whyNot).
export function noticeText(reason, begun = false) {
  switch (reason) {
    case "blocked":
      return "The browser is holding the sound back. Tap the page to hear it."
    case "device":
      return "The server's voice could not be used, so this device's own voice is reading."
    case "off":
      return "Not read aloud: no voice is set up on the server."
    case "update":
      return "Not read aloud: update the Joseph app to hear the server's voice."
    case "none":
      return "Not read aloud: this browser cannot play it."
    case "long":
      return begun
        ? "The rest is not read aloud: a part of this reply takes too long to say."
        : "Not read aloud: this reply takes too long to say."
    default:
      return begun
        ? "The rest could not be read aloud: the server's voice did not answer."
        : "Not read aloud: the server's voice did not answer."
  }
}

const noticed = new Set()

function notice(text) {
  for (const listener of noticed) listener(text)
}

// Has `callback` told each notice, as text.
export function onNotice(callback) {
  noticed.add(callback)
  return () => noticed.delete(callback)
}

// Whether the page has said why nothing reads. Once is enough for a page.
let explained = false

// The answer to a question asked over the lock screen (assist.js), which
// the app shows and which is no reply in the conversation. Which voice
// reads it is engine()'s to say. For the server's, `readAnswer` has the app
// play it. The phone's own voice reads it when the app is told of the
// answer, so assist.js calls `holdForAnswer` before that and `answerSpoken`
// once the app says it is over. Either way `ended` is called when it is
// over however it ended, and replies that come meanwhile wait until then.
// The app's player remembers one reading, so the answer has one of its own.
let answered = null
// Whether it is the phone's own voice that reads the answer.
let phoneAnswers = false
// Whether one may be about to come (awaitAnswer).
let awaited = false

const answerPlayer = appPlayer()

const answers = serverReader({
  player: () => answerPlayer,
  ended: () => answerOver(),
  notify: () => {},
  deviceVoice: deviceMayRead,
})

function answerOver() {
  const ended = answered
  answered = null
  phoneAnswers = false
  if (!ended) return
  ended()
  // Not at once: what ended the answer may be a new gesture, which is
  // about to open the microphone.
  setTimeout(() => speaker.next())
}

export function readAnswer(id, text, ended) {
  stopAnswer()
  speaker.silence()
  answered = ended
  answers.read({id, chunks: chunks([text])})
}

// The phone's own voice is about to read the answer: whatever it was
// reading stops first, since a new reading takes the place of the old one.
export function holdForAnswer(ended) {
  stopAnswer()
  speaker.silence()
  answered = ended
  phoneAnswers = true
}

// The gesture's words may still get an answer (assist.js): replies wait,
// or one that has just begun would be cut off by it. What waits goes on
// once `on` is false, unless there is an answer to read first.
export function awaitAnswer(on) {
  if (awaited === on) return
  awaited = on
  // Not at once, as in answerOver.
  if (!on) setTimeout(() => speaker.next())
}

// The phone's own voice has read the answer, or could not.
export function answerSpoken() {
  if (phoneAnswers) answerOver()
}

export function stopAnswer() {
  answers.stop()
  if (phoneAnswers) voices.app.stop()
  answerOver()
}

// The voice that reads on this device, or null.
export function voiceFor(agent) {
  const kind = engine(agent)
  return kind ? voices[kind] : null
}

// What reads, and what it is reading.
let lastId = 0
const listeners = new Set()

export const speaker = {
  queue: [],
  current: null,
  held: false,

  // Reads `chunks` after whatever is waiting.
  add(chunks) {
    if (chunks.length === 0) return
    this.queue.push({id: `r${++lastId}`, chunks})
    if (this.queue.length > QUEUE) this.queue.splice(0, this.queue.length - QUEUE)
    this.next()
  },

  // Reads `chunks` at once, in place of anything else.
  sayNow(chunks) {
    this.stop()
    this.add(chunks)
  },

  next() {
    if (this.current || this.held || awaited || answered || this.queue.length === 0) return
    const voice = voiceFor()
    if (!voice) {
      this.queue = []
      if (!explained) notice(noticeText(whyNot()))
      explained = true
      return
    }
    this.current = {...this.queue.shift(), voice}
    changed()
    voice.speak(this.current)
  },

  // One message has been read, or failed: on to the next.
  ended(id) {
    if (!this.current || this.current.id !== id) return
    this.current = null
    changed()
    this.next()
  },

  stop() {
    this.queue = []
    this.silence()
  },

  // Stops what is being read, if anything.
  silence() {
    const was = this.current
    this.current = null
    if (was) {
      was.voice.stop()
      changed()
    }
  },

  // The microphone is open: nothing is read until it closes, and what was
  // being read stops.
  hold(on) {
    this.held = on
    if (on) {
      this.silence()
    } else {
      this.next()
    }
  },

  speaking() {
    return this.current !== null
  },
}

function changed() {
  for (const listener of listeners) listener(speaker.speaking())
}

// Has `callback` told whether something is being read, when that changes.
export function onSpeaking(callback) {
  listeners.add(callback)
  return () => listeners.delete(callback)
}

// The screen stays on while something is being read (wake_lock.js).
onSpeaking(screenReason(READ_ALOUD))

// Reads item.chunks with the browser's own voice, and calls `done` once,
// or more than once, when that is over.
function browserSpeak(item, done) {
  const synth = window.speechSynthesis
  synth.cancel()
  const lang = document.documentElement.lang || navigator.language || "en"
  const voice = pickVoice(synth.getVoices(), navigator.language || lang)
  item.chunks.forEach((chunk, index) => {
    const utterance = new window.SpeechSynthesisUtterance(chunk)
    if (voice) {
      utterance.voice = voice
      utterance.lang = voice.lang
    } else {
      utterance.lang = navigator.language || lang
    }
    if (index === item.chunks.length - 1) {
      utterance.onend = done
      utterance.onerror = done
    } else {
      // A chunk that fails ends the message: the rest would make no sense.
      utterance.onerror = event => {
        if (event.error !== "interrupted" && event.error !== "canceled") synth.cancel()
        done()
      }
    }
    synth.speak(utterance)
  })
}

let installed = false

function install() {
  if (installed) return
  installed = true
  onApp("speech", ({id, state}) => {
    // The server's voice hears the app itself (appPlayer).
    if (speaker.current?.voice.kind !== "app") return
    if (state === "done" || state === "stopped" || state === "error") speaker.ended(id)
  })
  // Browsers let a page make sound once the user has touched it.
  const touched = () => {
    if (!inApp() && readAloudOn() && engine() === "server") player().touched()
  }
  for (const type of ["pointerup", "click", "keydown"]) document.addEventListener(type, touched, {capture: true, passive: true})
  window.addEventListener("joseph:dictation", event => {
    const state = event.detail && event.detail.state
    speaker.hold(state === "starting" || state === "listening")
  })
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && speaker.speaking()) userStops()
  })
  // Chrome loads its voices after the page; asking for them starts that.
  if (window.speechSynthesis) window.speechSynthesis.getVoices()
}

// The dashboard's element by the message box (#read-aloud), with its
// "Stop reading" button. It watches #messages.
export const ReadAloud = {
  mounted() {
    install()
    this.list = document.getElementById(this.el.dataset.messages || "messages")
    this.button = this.el.querySelector("[data-read-aloud-stop]")
    this.button.addEventListener("click", () => userStops())
    this.notice = this.el.querySelector("[data-read-aloud-notice]")
    this.highest = this.list ? highestOf(this.list.children) : 0
    // Counts the changes of view, so that a reply still being claimed for
    // the one before is dropped. `claims` settles once they are all made.
    this.view = 0
    this.claims = Promise.resolve()
    this.observer = new MutationObserver(records => this.seen(records))
    if (this.list) this.observer.observe(this.list, {childList: true, attributes: true, attributeFilter: ["data-filter"]})
    const unlisten = [onSpeaking(() => this.show()), onNotice(text => this.say(text))]
    this.unlisten = () => unlisten.forEach(stop => stop())
    this.show()
  },

  seen(records) {
    // A change of view brings older messages back: none of them is read.
    // What was being read, and what waited, belonged to the view before.
    const viewChanged = records.some(record => record.type === "attributes")
    if (viewChanged) {
      this.view++
      speaker.stop()
    }
    const items = this.list.children
    if (!viewChanged && readAloudOn()) {
      const replies = newMessages(items, this.highest).map(({seq, el}) => ({seq, chunks: speechOf(el)}))
      const view = this.view
      if (sharesReading()) this.claims = this.claims.then(() => this.share(replies, view))
      else for (const {chunks} of replies) speaker.add(chunks)
    }
    this.highest = highestOf(items, this.highest)
  },

  // Reads those of the replies that no other tab has taken.
  async share(replies, view) {
    const stale = () => view !== this.view || !readAloudOn()
    for (const {seq, chunks} of replies) {
      if (chunks.length === 0) continue
      const ms = patience(speaker.speaking())
      if (ms > 0) await new Promise(resolve => setTimeout(resolve, ms))
      if (stale()) return
      if ((await claim(nameOf(seq, chunks))) && !stale()) speaker.add(chunks)
    }
  },

  // The button is there while something is read, and the notice for a
  // while after it came.
  show() {
    this.button.hidden = !speaker.speaking()
    this.el.hidden = this.button.hidden && this.notice.textContent === ""
  },

  say(text) {
    window.clearTimeout(this.timer)
    // Shown first, so that a screen reader sees the words change.
    this.el.hidden = false
    this.notice.textContent = text
    this.timer = window.setTimeout(() => {
      this.notice.textContent = ""
      this.show()
    }, NOTICE_MS)
    this.show()
  },

  destroyed() {
    this.view++
    window.clearTimeout(this.timer)
    this.observer.disconnect()
    this.unlisten()
    speaker.stop()
  },
}

// The settings' section (#settings-read-aloud): the switch, another that
// lets the device's own voice read where the server's cannot, a line that
// says which voice reads, and a button to hear it. The server's voice is
// named in data-voice, which LiveView keeps up to date.
export const ReadAloudSetting = {
  mounted() {
    install()
    this.box = this.el.querySelector("[data-read-aloud-on]")
    this.state = this.el.querySelector("[data-read-aloud-state]")
    this.tryButton = this.el.querySelector("[data-read-aloud-try]")
    this.device = this.el.querySelector("[data-read-aloud-device]")
    this.box.checked = readAloudOn()
    this.device.checked = deviceVoiceOn()
    this.device.addEventListener("change", () => {
      setDeviceVoice(this.device.checked)
      this.describe()
    })
    this.box.addEventListener("change", () => {
      setReadAloud(this.box.checked)
      this.describe()
    })
    this.tryButton.addEventListener("click", () => {
      this.describe()
      speaker.sayNow(["This is how Joseph's replies will sound."])
    })
    this.info = null
    const unlisten = [
      onApp("speech-info", info => {
        this.info = info
        this.describe()
      }),
      // The notice by the message box is behind the settings.
      onNotice(text => (this.state.textContent = text)),
    ]
    this.unlisten = () => unlisten.forEach(stop => stop())
    if (deviceEngine() === "app") tellApp({type: "speech-info"})
    this.voices = () => this.describe()
    if (window.speechSynthesis) window.speechSynthesis.addEventListener("voiceschanged", this.voices)
    this.describe()
  },

  updated() {
    this.describe()
  },

  describe() {
    const kind = engine()
    // One that is on can always be turned off.
    this.box.disabled = kind === null && !this.box.checked
    this.tryButton.disabled = kind === null
    this.device.disabled = deviceEngine() === null
    const voice = {
      server: () => this.el.dataset.voice,
      browser: () => pickVoice(window.speechSynthesis.getVoices(), navigator.language),
    }[kind]
    this.state.textContent = describe(kind, this.info, voice ? voice() : null, kind === null ? whyNot() : null)
  },

  destroyed() {
    this.unlisten()
    if (window.speechSynthesis) window.speechSynthesis.removeEventListener("voiceschanged", this.voices)
  },
}

// The settings' line about the voice. `voice` is the server's voice's name
// or the browser's voice, and `why` is whyNot()'s answer when none reads.
export function describe(kind, info, voice, why = "none") {
  if (kind === null) {
    if (why === "update") return `Update the Joseph app to ${APP_PLAY_SINCE.join(".")} or later to hear the server's voice.`
    if (why === "off") return "No voice is set up on the server, so nothing is read aloud. You can let this device's own voice read instead."
    return "This browser cannot read aloud."
  }
  if (kind === "server") return voice ? `Read by the server, in the voice ${voice}.` : "Read by the server's voice."
  if (kind === "app") {
    if (!info) return "Read by this phone's text-to-speech."
    if (info.ready === false) return "This phone's text-to-speech is not ready. Check Android's text-to-speech settings."
    const name = info.engine || "this phone's text-to-speech"
    return info.voice ? `Read by ${name}, voice ${info.voice}.` : `Read by ${name}.`
  }
  return voice ? `Read by this browser's voice ${voice.name} (${voice.lang}).` : "Read by this browser's default voice."
}
