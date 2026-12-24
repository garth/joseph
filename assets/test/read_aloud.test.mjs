import {test} from "node:test"
import assert from "node:assert/strict"
import {pickVoice, newMessages, highestOf, describe, engine, voices, voiceFor, speaker} from "../js/read_aloud.js"

const voice = (name, lang, extra = {}) => ({name, lang, localService: false, default: false, ...extra})

test("pickVoice prefers the very language on the device, then a service, then a neighbour", () => {
  const us = voice("US", "en-US", {localService: true, default: true})
  const gbOnline = voice("GB online", "en-GB")
  const gbLocal = voice("GB local", "en-GB", {localService: true})
  const de = voice("DE", "de-DE", {localService: true})
  assert.equal(pickVoice([us, gbOnline, gbLocal, de], "en-GB"), gbLocal)
  assert.equal(pickVoice([us, gbOnline, de], "en-GB"), gbOnline)
  assert.equal(pickVoice([us, de], "en-GB"), us)
  assert.equal(pickVoice([us, de], "fr-FR"), us)
  assert.equal(pickVoice([voice("x", "de-DE")], "fr-FR"), null)
  assert.equal(pickVoice([], "en-GB"), null)
  // Android's names have an underscore.
  assert.equal(pickVoice([voice("u", "en_GB")], "en-GB").name, "u")
})

// Just enough of a list item for newMessages.
const item = (id, {own = false, text = true} = {}) => ({
  id,
  hasAttribute: name => name === "data-own" && own,
  querySelector: selector => (selector === ".markdown" && text ? {id: `${id}-text`} : null),
})

test("newMessages finds Joseph's messages above the highest seen, in order", () => {
  const items = [
    item("messages-earlier"),
    item("messages-4"),
    item("messages-9"),
    item("messages-7", {own: true}),
    item("messages-8"),
    item("messages-6", {text: false}),
    item("messages-empty"),
  ]
  assert.deepEqual(
    newMessages(items, 5).map(m => m.seq),
    [8, 9]
  )
  assert.deepEqual(newMessages(items, 9), [])
  assert.equal(newMessages(items, 8)[0].el.id, "messages-9-text")
})

test("highestOf is the largest message number, never below where it started", () => {
  assert.equal(highestOf([item("messages-3"), item("messages-earlier"), item("messages-12")]), 12)
  assert.equal(highestOf([item("messages-3")], 20), 20)
  assert.equal(highestOf([]), 0)
})

test("describe says which voice reads", () => {
  assert.equal(describe(null), "This browser cannot read aloud.")
  assert.equal(describe("app", null), "Read by this phone's text-to-speech.")
  assert.equal(
    describe("app", {engine: "Speech Services by Google", voice: "en-gb-x-gbd-local", ready: true}),
    "Read by Speech Services by Google, voice en-gb-x-gbd-local."
  )
  assert.match(describe("app", {ready: false}), /not ready/)
  assert.equal(describe("browser", null, voice("Daniel", "en-GB")), "Read by this browser's voice Daniel (en-GB).")
  assert.equal(describe("browser", null, null), "Read by this browser's default voice.")
})

test("the app speaks for the page from 0.4.1 on", () => {
  const agent = version => `Mozilla/5.0 (Linux; Android 17) Chrome/140 Mobile JosephAndroid/${version}`
  assert.equal(engine(agent("0.4.1")), "app")
  assert.equal(engine(agent("0.10.1")), "app")
  // 0.4.0 brought the camera for the login page and no speech.
  assert.equal(engine(agent("0.4.0")), null)
  // An older app, or a browser, has the browser's voice where there is one;
  // node has none.
  assert.equal(engine(agent("0.3.0")), null)
  assert.equal(engine("Mozilla/5.0 Chrome/140"), null)
})

test("each voice is used only through kind, speak and stop", () => {
  for (const voice of Object.values(voices)) {
    assert.deepEqual(Object.keys(voice).sort(), ["kind", "speak", "stop"])
    assert.equal(voices[voice.kind], voice)
  }
  assert.equal(voiceFor("Mozilla/5.0 Chrome/140"), null)
})

test("the speaker drives whichever voice reads, through that interface", () => {
  // A stand-in for the browser's voice, as a voice made on the server
  // would stand in later.
  const calls = []
  const browser = voices.browser
  globalThis.window = {speechSynthesis: {}, SpeechSynthesisUtterance: function () {}}
  voices.browser = {
    kind: "browser",
    speak: item => calls.push(["speak", item.chunks]),
    stop: () => calls.push(["stop"]),
  }
  try {
    speaker.add(["One."])
    speaker.add(["Two."])
    assert.deepEqual(calls, [["speak", ["One."]]])
    speaker.ended(speaker.current.id)
    assert.deepEqual(calls.at(-1), ["speak", ["Two."]])
    // The microphone opening stops it, and closing it reads what waits.
    speaker.add(["Three."])
    speaker.hold(true)
    assert.deepEqual(calls.at(-1), ["stop"])
    speaker.hold(false)
    assert.deepEqual(calls.at(-1), ["speak", ["Three."]])
    speaker.stop()
    assert.deepEqual(calls.at(-1), ["stop"])
    assert.equal(speaker.speaking(), false)
  } finally {
    voices.browser = browser
    delete globalThis.window
  }
})
