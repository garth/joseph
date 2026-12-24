// Reading Joseph's replies aloud (issue #52). It is a setting of each
// device, kept in the browser's local storage and off until the user turns
// it on in the settings (the ReadAloudSetting hook). While it is on, each
// new message from Joseph that the conversation shows is read aloud, in
// the order they come, by speech_text.js's rules: no code blocks and no
// addresses.
//
// The voice is the platform's own:
//
//   * In the Android app from APP_SPEECH_SINCE on, the phone's
//     TextToSpeech, which the app drives (Speech.kt). The app stops it when
//     the screen goes off, unless it is the reply to the gesture.
//   * Anywhere else, the browser's speechSynthesis, with a voice for the
//     page's language that the device has itself where there is one
//     (pickVoice).
//   * A browser with neither says so in the settings.
//
// Each of those is a voice in `voices`, behind one small interface, and
// the speaker knows nothing else about them. Speech made on the server
// would be a third voice there; docs/architecture/dictation.md says where
// it plugs in.
//
// What starts it: the ReadAloud hook, on #read-aloud by the dashboard's
// message box, watches #messages. A message counts as new when its
// number is above every one the list had when the page was drawn, so
// messages the list shows again (a change of topic, the earlier ones
// loaded, a reconnection that draws the list again) are not read, and a
// change of view (data-filter) reads nothing of what it brings and stops
// what was being read, with what waited after it. Once three are waiting
// only the newest three are kept.
//
// What stops it: the "Stop reading" button the hook shows while it reads,
// Escape, the microphone opening (a dictation, a push-to-talk press or the
// assistant gesture: the Dictation hook says so with a joseph:dictation
// event), and leaving the page. A dictation holds back what arrives while
// it lasts, and reading starts again once it has ended.
//
// The messages with the app (android.js lists the others):
//
//   page -> app   {type: "speak", id, chunks}
//                                       read these pieces of text, in order
//   page -> app   {type: "speak-stop"}  stop reading and forget the rest
//   app -> page   {type: "speech", id, state}
//                                       "start", "done" (all of it read),
//                                       "stopped" or "error"
//   page -> app   {type: "speech-info"}
//   app -> page   {type: "speech-info", engine, voice, ready}
//                                       the TextToSpeech engine's name and
//                                       voice, for the settings
//
// The pure parts (pickVoice, newMessages) are tested in node, in
// assets/test/read_aloud.test.mjs, and the rest in a browser, in
// assets/test/read_aloud_dom.test.mjs.

import {appSince, onApp, tellApp} from "./android.js"
import {speechOf} from "./speech_text.js"
import {screenReason, READ_ALOUD} from "./wake_lock.js"

export const SETTING = "joseph:read-aloud"
// The first version of the Android app that speaks for the page.
export const APP_SPEECH_SINCE = [0, 4, 1]
// The most messages kept waiting to be read.
export const QUEUE = 3

export function readAloudOn() {
  try {
    return window.localStorage.getItem(SETTING) === "on"
  } catch (_error) {
    return false
  }
}

export function setReadAloud(on) {
  try {
    if (on) window.localStorage.setItem(SETTING, "on")
    else window.localStorage.removeItem(SETTING)
  } catch (_error) {}
  if (!on) speaker.stop()
}

// Which voice reads: "app", "browser" or null for none.
export function engine(agent = typeof navigator === "undefined" ? "" : navigator.userAgent) {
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
      browserSpeak(item)
    },
    stop() {
      if (typeof window !== "undefined" && window.speechSynthesis) window.speechSynthesis.cancel()
    },
  },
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
    if (this.current || this.held || this.queue.length === 0) return
    const voice = voiceFor()
    if (!voice) {
      this.queue = []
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

function browserSpeak(item) {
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
      utterance.onend = () => speaker.ended(item.id)
      utterance.onerror = () => speaker.ended(item.id)
    } else {
      // A chunk that fails ends the message: the rest would make no sense.
      utterance.onerror = event => {
        if (event.error !== "interrupted" && event.error !== "canceled") synth.cancel()
        speaker.ended(item.id)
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
    if (state === "done" || state === "stopped" || state === "error") speaker.ended(id)
  })
  window.addEventListener("joseph:dictation", event => {
    const state = event.detail && event.detail.state
    speaker.hold(state === "starting" || state === "listening")
  })
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && speaker.speaking()) speaker.stop()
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
    this.button.addEventListener("click", () => speaker.stop())
    this.highest = this.list ? highestOf(this.list.children) : 0
    this.observer = new MutationObserver(records => this.seen(records))
    if (this.list) this.observer.observe(this.list, {childList: true, attributes: true, attributeFilter: ["data-filter"]})
    this.unlisten = onSpeaking(speaking => this.show(speaking))
    this.show(speaker.speaking())
  },

  seen(records) {
    // A change of view brings older messages back: none of them is read.
    // What was being read, and what waited, belonged to the view before.
    const viewChanged = records.some(record => record.type === "attributes")
    if (viewChanged) speaker.stop()
    const items = this.list.children
    if (!viewChanged && readAloudOn()) {
      for (const {el} of newMessages(items, this.highest)) speaker.add(speechOf(el))
    }
    this.highest = highestOf(items, this.highest)
  },

  show(speaking) {
    this.el.hidden = !speaking
  },

  destroyed() {
    this.observer.disconnect()
    this.unlisten()
    speaker.stop()
  },
}

// The settings' section (#settings-read-aloud): the switch, a line that
// says which voice reads, and a button to hear it.
export const ReadAloudSetting = {
  mounted() {
    install()
    this.box = this.el.querySelector("[data-read-aloud-on]")
    this.state = this.el.querySelector("[data-read-aloud-state]")
    this.tryButton = this.el.querySelector("[data-read-aloud-try]")
    this.box.checked = readAloudOn()
    this.box.addEventListener("change", () => {
      setReadAloud(this.box.checked)
      this.describe()
    })
    this.tryButton.addEventListener("click", () =>
      speaker.sayNow(["This is how Joseph's replies will sound."])
    )
    this.info = null
    this.unlisten = onApp("speech-info", info => {
      this.info = info
      this.describe()
    })
    if (engine() === "app") tellApp({type: "speech-info"})
    this.voices = () => this.describe()
    if (window.speechSynthesis) window.speechSynthesis.addEventListener("voiceschanged", this.voices)
    this.describe()
  },

  describe() {
    const kind = engine()
    this.box.disabled = kind === null
    this.tryButton.disabled = kind === null
    this.state.textContent = describe(kind, this.info, kind === "browser" ? pickVoice(window.speechSynthesis.getVoices(), navigator.language) : null)
  },

  destroyed() {
    this.unlisten()
    if (window.speechSynthesis) window.speechSynthesis.removeEventListener("voiceschanged", this.voices)
  },
}

// The settings' line about the voice.
export function describe(kind, info, voice) {
  if (kind === null) return "This browser cannot read aloud."
  if (kind === "app") {
    if (!info) return "Read by this phone's text-to-speech."
    if (info.ready === false) return "This phone's text-to-speech is not ready. Check Android's text-to-speech settings."
    const name = info.engine || "this phone's text-to-speech"
    return info.voice ? `Read by ${name}, voice ${info.voice}.` : `Read by ${name}.`
  }
  return voice ? `Read by this browser's voice ${voice.name} (${voice.lang}).` : "Read by this browser's default voice."
}
