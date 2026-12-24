import {test} from "node:test"
import assert from "node:assert/strict"
import {AT_ONCE, LOOK_AHEAD, askSpeech, piecesOf, readWav, serverReader} from "../js/server_voice.js"

test("the first piece is about a sentence, and nothing is lost", () => {
  const long = "The tests pass on the branch now. " + "Nothing else changed in this file. ".repeat(6).trim()
  const pieces = piecesOf([long, "A second chunk."])
  assert.equal(pieces[0], "The tests pass on the branch now.")
  assert.ok(pieces[1].length <= 160)
  assert.equal(pieces.join(" "), `${long} A second chunk.`)

  // A very short sentence takes the next one with it.
  assert.deepEqual(piecesOf(["Yes. It is done. I pushed the branch."]), ["Yes. It is done. I pushed the branch."])
  assert.deepEqual(piecesOf(["Done. The pull request is open now. Shall I merge it?"]), [
    "Done. The pull request is open now.",
    "Shall I merge it?",
  ])
  assert.deepEqual(piecesOf(["No full stop here"]), ["No full stop here"])
  assert.deepEqual(piecesOf([]), [])
})

function wav(samples, {rate = 22050, bits = 16, channels = 1, extra = false} = {}) {
  const note = extra ? 8 + 6 : 0
  const buffer = new ArrayBuffer(44 + note + samples.length * 2)
  const view = new DataView(buffer)
  const word = (at, text) => [...text].forEach((c, i) => view.setUint8(at + i, c.charCodeAt(0)))
  word(0, "RIFF")
  view.setUint32(4, buffer.byteLength - 8, true)
  word(8, "WAVEfmt ")
  view.setUint32(16, 16, true)
  view.setUint16(20, 1, true)
  view.setUint16(22, channels, true)
  view.setUint32(24, rate, true)
  view.setUint32(28, rate * 2, true)
  view.setUint16(32, 2, true)
  view.setUint16(34, bits, true)
  if (extra) {
    word(36, "LIST")
    view.setUint32(40, 5, true)
  }
  word(36 + note, "data")
  view.setUint32(40 + note, samples.length * 2, true)
  samples.forEach((s, i) => view.setInt16(44 + note + i * 2, s, true))
  return buffer
}

test("readWav takes the server's sound and nothing else", () => {
  const sound = readWav(wav([0, 16384, -32768]))
  assert.equal(sound.rate, 22050)
  assert.deepEqual([...sound.samples], [0, 0.5, -1])
  // A part it does not know, of an odd length, is passed over.
  assert.deepEqual([...readWav(wav([16384], {extra: true})).samples], [0.5])
  assert.equal(readWav(wav([1], {bits: 8})), null)
  assert.equal(readWav(wav([1], {channels: 2})), null)
  assert.equal(readWav(new TextEncoder().encode("<!doctype html><html>").buffer), null)
  assert.equal(readWav(new ArrayBuffer(3)), null)
  // Cut short, it gives what is there.
  assert.equal(readWav(wav([1, 2, 3]).slice(0, 48)).samples.length, 2)
})

// A reader whose requests and player the test answers.
function setUp({deviceVoice = false, ahead} = {}) {
  const log = []
  const asked = []
  let events = null
  const reader = serverReader({
    player: () => ({
      start: (id, given) => {
        events = given
        log.push(["start", id])
      },
      play: (index, sound) => log.push(["play", index, sound]),
      end: end => log.push(["end", end]),
      stop: () => log.push(["stop"]),
    }),
    ask: (text, signal) =>
      new Promise((resolve, reject) => asked.push({text, signal, resolve, fail: reason => reject(Object.assign(new Error(reason), {reason}))})),
    ended: id => log.push(["ended", id]),
    notify: (reason, {begun}) => log.push(["notify", reason, begun]),
    deviceVoice: () => deviceVoice,
    ...(ahead ? {ahead} : {}),
  })
  const tick = () => new Promise(resolve => setTimeout(resolve, 0))
  return {reader, log, asked, events: () => events, tick}
}

const six = ["One is a sentence of its own.", "Two.", "Three.", "Four.", "Five.", "Six."]

test("pieces are played in order, however they arrive, and no more are asked for than are needed", async () => {
  const {reader, log, asked, events, tick} = setUp()
  reader.read({id: "r1", chunks: six})
  // The first has the server to itself.
  assert.equal(asked.length, 1)
  asked[0].resolve("a")
  await tick()
  assert.deepEqual(log, [["start", "r1"], ["play", 0, "a"]])
  assert.equal(asked.length, 1 + AT_ONCE)

  asked[2].resolve("c")
  await tick()
  assert.equal(log.length, 2, "the third waits for the second")
  asked[1].resolve("b")
  await tick()
  assert.deepEqual(log.slice(2), [["play", 1, "b"], ["play", 2, "c"]])

  // Three ahead of the first, which is still being heard.
  assert.equal(asked.length, 1 + LOOK_AHEAD)
  asked[3].resolve("d")
  await tick()
  assert.equal(asked.length, 1 + LOOK_AHEAD)
  events().heard(1)
  assert.equal(asked.length, 2 + LOOK_AHEAD)
  events().heard(2)
  asked[4].resolve("e")
  asked[5].resolve("f")
  await tick()
  assert.deepEqual(log.slice(-3), [["play", 4, "e"], ["play", 5, "f"], ["end", {}]])
  assert.ok(!log.some(([what]) => what === "ended"), "it ends once it has been heard")
  events().done()
  assert.deepEqual(log.at(-1), ["ended", "r1"])
})

test("a page out of sight asks for everything while it can", async () => {
  const {reader, asked, tick} = setUp({ahead: () => Infinity})
  reader.read({id: "r1", chunks: six})
  for (let i = 0; i < six.length; i++) {
    asked[i].resolve("x")
    await tick()
  }
  assert.equal(asked.length, six.length)
})

test("stopping gives up the requests, and nothing that comes later is played", async () => {
  const {reader, log, asked, tick} = setUp()
  reader.read({id: "r1", chunks: six})
  asked[0].resolve("a")
  await tick()
  reader.stop()
  assert.ok(asked.every(({signal}) => signal.aborted))
  asked[1].resolve("b")
  asked[2].fail("stopped")
  await tick()
  assert.deepEqual(log, [["start", "r1"], ["play", 0, "a"], ["stop"]])
  assert.equal(asked.length, 3)
  reader.stop()
  assert.equal(log.length, 3)
})

test("a second reading takes the place of the first", async () => {
  const {reader, log, asked, tick} = setUp()
  reader.read({id: "r1", chunks: ["First of the two."]})
  reader.read({id: "r2", chunks: ["Second of the two."]})
  asked[0].resolve("old")
  asked[1].resolve("new")
  await tick()
  assert.deepEqual(log, [["start", "r1"], ["stop"], ["start", "r2"], ["play", 0, "new"], ["end", {}]])
})

test("when the server fails, what came before is played, and the device's voice is left out of it", async () => {
  const {reader, log, asked, events, tick} = setUp()
  reader.read({id: "r1", chunks: six})
  asked[0].resolve("a")
  await tick()
  asked[2].resolve("c")
  asked[1].fail("failed")
  await tick()
  assert.deepEqual(log.slice(1), [["play", 0, "a"], ["notify", "failed", true], ["end", {failed: true}]])
  assert.equal(asked.length, 3, "nothing more is asked for")
  events().done()
  assert.deepEqual(log.at(-1), ["ended", "r1"])
})

test("with the user's leave the device's voice reads the rest", async () => {
  const {reader, log, asked, tick} = setUp({deviceVoice: true})
  reader.read({id: "r1", chunks: six})
  asked[0].fail("off")
  await tick()
  assert.deepEqual(log.slice(1), [["notify", "device", false], ["end", {rest: six}]])
})

test("a piece with nothing to say is passed over", async () => {
  const {reader, log, asked, tick} = setUp()
  reader.read({id: "r1", chunks: ["A sentence before the picture.", "Second.", "Third."]})
  asked[0].resolve("a")
  await tick()
  asked[1].resolve(null)
  asked[2].resolve("c")
  await tick()
  assert.deepEqual(log.slice(1), [["play", 0, "a"], ["play", 2, "c"], ["end", {}]])
})

test("a player that cannot play says so once, and the reading ends", async () => {
  const {reader, log, asked, events, tick} = setUp()
  reader.read({id: "r1", chunks: ["Only this."]})
  events().failed("unplayable")
  assert.deepEqual(log.slice(1), [["notify", "unplayable", false], ["ended", "r1"]])
  asked[0].resolve("late")
  events().done()
  await tick()
  assert.equal(log.length, 3)
})

const answer = (status, type, body = "") =>
  new Response(body, {status, headers: {"content-type": type}})
const refusal = (status, error) => answer(status, "application/json", JSON.stringify({error}))

// An answer's body can be read once, so each one is made anew.
const busy = count => Array.from({length: count}, () => refusal(429, "busy"))

async function asking(replies, {retries = [1, 1], busyRetries = [1, 1, 1, 1]} = {}) {
  globalThis.document = {querySelector: () => ({getAttribute: () => "token"})}
  const requests = []
  const fetcher = async (url, options) => {
    requests.push({url, options})
    const reply = replies[requests.length - 1]
    if (reply instanceof Error) throw reply
    return reply
  }
  try {
    const sound = await askSpeech("Hello.", new AbortController().signal, {fetcher, retries, busyRetries})
    return {sound, requests}
  } catch (error) {
    return {reason: error.reason, requests}
  } finally {
    delete globalThis.document
  }
}

test("a request carries the words, the forgery token and nothing else, and is stored nowhere", async () => {
  const {sound, requests} = await asking([answer(200, "audio/wav", "RIFF")])
  assert.equal(new TextDecoder().decode(sound), "RIFF")
  const [{url, options}] = requests
  assert.equal(url, "/speech")
  assert.equal(options.method, "POST")
  assert.equal(options.cache, "no-store")
  assert.equal(options.headers["x-csrf-token"], "token")
  assert.deepEqual(JSON.parse(options.body), {text: "Hello."})
})

test("a refusal that may pass is asked again, and one that will not is not", async () => {
  let got = await asking([refusal(429, "busy"), new TypeError("no network"), answer(200, "audio/wav", "RIFF")])
  assert.ok(got.sound)
  assert.equal(got.requests.length, 3)

  got = await asking([refusal(503, "failed"), refusal(503, "failed"), refusal(503, "failed")])
  assert.equal(got.reason, "failed")
  assert.equal(got.requests.length, 3)

  // A busy server is given longer than one that fails: it may still be
  // making the pieces of a reading that was stopped.
  got = await asking([...busy(4), answer(200, "audio/wav", "RIFF")])
  assert.ok(got.sound)
  got = await asking(busy(5))
  assert.equal(got.reason, "failed")
  assert.equal(got.requests.length, 5)

  for (const [reply, reason] of [
    [refusal(503, "off"), "off"],
    [refusal(413, "too_long"), "failed"],
    [answer(403, "text/html"), "failed"],
    // The login page, which a logged-out device is sent to.
    [answer(200, "text/html", "<html>"), "failed"],
    [Object.assign(new Error("slow"), {name: "TimeoutError"}), "failed"],
  ]) {
    got = await asking([reply])
    assert.equal(got.reason, reason)
    assert.equal(got.requests.length, 1)
  }

  // Nothing to say is no failure.
  got = await asking([refusal(400, "empty")])
  assert.equal(got.sound, null)
})
