import {test} from "node:test"
import assert from "node:assert/strict"
import {
  DEVICE_VOICE,
  pickVoice,
  newMessages,
  highestOf,
  describe,
  engine,
  noticeText,
  whyNot,
  voices,
  voiceFor,
  speaker,
} from "../js/read_aloud.js"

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

test("describe says so when nothing reads, and names the server's voice", () => {
  assert.equal(describe("server", null, "Northern English Male"), "Read by the server, in the voice Northern English Male.")
  assert.match(describe(null, null, null, "update"), /^Update the Joseph app to 0\.6\.0 or later/)
  assert.match(describe(null, null, null, "off"), /^No voice is set up on the server/)
  assert.equal(describe(null, null, null, "none"), "This browser cannot read aloud.")
})

const agent = version => `Mozilla/5.0 (Linux; Android 17) Chrome/140 Mobile JosephAndroid/${version}`
const browser = "Mozilla/5.0 Chrome/140"

test("the app speaks for the page from 0.4.1 on, where the user lets the device's voice read", () => {
  const device = version => engine(agent(version), {server: false, device: true})
  assert.equal(device("0.4.1"), "app")
  assert.equal(device("0.10.1"), "app")
  // 0.4.0 brought the camera for the login page and no speech.
  assert.equal(device("0.4.0"), null)
  // An older app, or a browser, has the browser's voice where there is one;
  // node has none.
  assert.equal(device("0.3.0"), null)
  assert.equal(engine(browser, {server: false, device: true}), null)
})

test("the server's voice comes first, and the device's own never reads unasked", () => {
  globalThis.window = {AudioContext: function () {}, speechSynthesis: {}, SpeechSynthesisUtterance: function () {}}
  try {
    for (const device of [false, true]) {
      assert.equal(engine(browser, {server: true, device}), "server")
      assert.equal(engine(agent("0.6.0"), {server: true, device}), "server")
      assert.equal(engine(agent("1.0.0"), {server: true, device}), "server")
    }
    // Without the user's leave there is no other voice.
    assert.equal(engine(browser, {server: false, device: false}), null)
    assert.equal(engine(agent("0.6.0"), {server: false, device: false}), null)
    assert.equal(engine(agent("0.5.0"), {server: true, device: false}), null)
    // With it, the device's reads where the server's cannot.
    assert.equal(engine(browser, {server: false, device: true}), "browser")
    assert.equal(engine(agent("0.6.0"), {server: false, device: true}), "app")
    assert.equal(engine(agent("0.5.0"), {server: true, device: true}), "app")
    // An app too old to play the server's voice never has the page play it
    // instead: the page does not know whether the phone is locked.
    assert.notEqual(engine(agent("0.5.0"), {server: true, device: true}), "server")

    assert.equal(whyNot(agent("0.5.0"), {server: true}), "update")
    assert.equal(whyNot(agent("0.6.0"), {server: false}), "off")
    assert.equal(whyNot(browser, {server: false}), "off")
  } finally {
    delete globalThis.window
  }
  assert.equal(whyNot(browser, {server: false}), "none")
})

test("a notice says what was not read", () => {
  assert.match(noticeText("failed"), /^Not read aloud/)
  assert.match(noticeText("failed", true), /^The rest could not be read aloud/)
  assert.match(noticeText("long"), /^Not read aloud: this reply takes too long/)
  assert.match(noticeText("long", true), /^The rest is not read aloud/)
  assert.match(noticeText("blocked"), /Tap the page/)
  assert.match(noticeText("device"), /this device's own voice/)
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
  globalThis.window = {
    speechSynthesis: {},
    SpeechSynthesisUtterance: function () {},
    localStorage: {getItem: name => (name === DEVICE_VOICE ? "on" : null)},
  }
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
