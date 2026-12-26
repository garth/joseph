// Tests for assets/js/login_scan.js that need no browser: what counts as a
// login, when the button shows, and that the camera is let go. The dialog
// is tested in login_scan_dom.test.mjs.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {
  MESSAGES,
  cameraProblem,
  hasCamera,
  loadDecoder,
  openReader,
  parseLogin,
  scanner,
} from "../js/login_scan.js"
import {readQR} from "../js/qr_decoder.js"
import {encodeQR} from "../vendor/qr/index.js"

const ORIGIN = "https://joseph.example"
const TOKEN = "MadeUpTokenForTheTests-0123456789_abcdefghi"
const LINK = `${ORIGIN}/login/link/${TOKEN}`

test("a login link for this address is a login, sent as its path alone", () => {
  assert.equal(TOKEN.length, 43)
  assert.deepEqual(parseLogin(LINK, ORIGIN), {login: `/login/link/${TOKEN}`})
  // The same origin, written another way.
  assert.deepEqual(parseLogin(`HTTPS://Joseph.Example:443/login/link/${TOKEN}`, ORIGIN), {
    login: `/login/link/${TOKEN}`,
  })
  assert.deepEqual(parseLogin(`http://localhost:4000/login/link/${TOKEN}`, "http://localhost:4000"), {
    login: `/login/link/${TOKEN}`,
  })
})

test("a code as joseph login prints it is a login", () => {
  assert.deepEqual(parseLogin("7K3M-9QXZ", ORIGIN), {login: "7K3M-9QXZ"})
})

test("a login link for another address is not", () => {
  for (const address of [
    "https://elsewhere.example",
    // Another scheme or port is another origin.
    "http://joseph.example",
    "https://joseph.example:8443",
    // Names that only look like this one.
    "https://joseph.example.evil.example",
    "https://evil-joseph.example",
    "https://joseph.examp1e",
    "https://jоseph.example", // a Cyrillic о
    "https://joseph.example.",
  ]) {
    assert.deepEqual(parseLogin(`${address}/login/link/${TOKEN}`, ORIGIN), {problem: "elsewhere"}, address)
  }
})

test("anything else is not a login", () => {
  for (const text of [
    "",
    "hello",
    ORIGIN,
    `${ORIGIN}/`,
    // The wrong path.
    `${ORIGIN}/login`,
    `${ORIGIN}/login/link/`,
    `${ORIGIN}/login/code/${TOKEN}`,
    `${ORIGIN}/x/login/link/${TOKEN}`,
    `${ORIGIN}//login/link/${TOKEN}`,
    `${ORIGIN}/LOGIN/LINK/${TOKEN}`,
    `${ORIGIN}/x/../login/link/${TOKEN}`,
    `${ORIGIN}/login/%6cink/${TOKEN}`,
    `/login/link/${TOKEN}`,
    `//joseph.example/login/link/${TOKEN}`,
    // Something after the token, or a token of another length or alphabet.
    `${LINK}/`,
    `${LINK}?next=https://evil.example`,
    `${LINK}#x`,
    `${LINK}a`,
    LINK.slice(0, -1),
    `${LINK.slice(0, -1)}+`,
    // White space and control characters, which URL would drop.
    ` ${LINK}`,
    `${LINK}\n`,
    `${ORIGIN}/login/\tlink/${TOKEN}`,
    `https://joseph.exa\nmple/login/link/${TOKEN}`,
    `${LINK}\u0000`,
    // A user name before the host, or a backslash for a slash.
    `https://joseph.example@evil.example/login/link/${TOKEN}`,
    `https://user:pass@joseph.example/login/link/${TOKEN}`,
    `https://evil.example\\@joseph.example/login/link/${TOKEN}`,
    `https:\\\\joseph.example\\login\\link\\${TOKEN}`,
    // Other schemes.
    `javascript:alert(1)//joseph.example/login/link/${TOKEN}`,
    "javascript:alert(1)",
    `data:text/html,<script>location="${LINK}"</script>`,
    `blob:${LINK}`,
    `view-source:${LINK}`,
    `intent://joseph.example/login/link/${TOKEN}#Intent;scheme=https;end`,
    "WIFI:S:home;T:WPA;P:secret;;",
    // Two lines, one of them good.
    `${LINK}\n${LINK}`,
    // Codes that are not as printed.
    "7K3M9QXZ",
    "7k3m-9qxz",
    "7K3M-9QX",
    "7K3M-9QXZZ",
    "7K3M-9QXZ ",
    "OK3M-9QXZ",
    "IK3M-9QXZ",
    "LK3M-9QXZ",
    "UK3M-9QXZ",
    "7K3M–9QXZ",
    "7K3M-9QXZ\n7K3M-9QXZ",
  ]) {
    assert.deepEqual(parseLogin(text, ORIGIN), {problem: "other"}, JSON.stringify(text))
  }
  for (const text of [null, undefined, 7, {}, [LINK]]) {
    assert.deepEqual(parseLogin(text, ORIGIN), {problem: "other"})
  }
})

test("a page with no origin of its own takes no link", () => {
  assert.deepEqual(parseLogin(LINK, "null"), {problem: "elsewhere"})
})

test("each way the camera can fail has its own words", () => {
  const named = name => Object.assign(new Error("x"), {name})
  assert.equal(cameraProblem(named("NotAllowedError")), "refused")
  assert.equal(cameraProblem(named("SecurityError")), "refused")
  assert.equal(cameraProblem(named("NotFoundError")), "none")
  assert.equal(cameraProblem(named("NotReadableError")), "busy")
  assert.equal(cameraProblem(named("AbortError")), "busy")
  assert.equal(cameraProblem(named("TypeError")), "failed")
  assert.equal(cameraProblem(undefined), "failed")
  for (const state of ["refused", "none", "busy", "failed"]) assert.ok(MESSAGES[state])
})

// A window with a camera, changed by `parts`.
const camera = {kind: "videoinput", label: ""}
const microphone = {kind: "audioinput", label: ""}
function win({devices = [microphone, camera], secure = true, agent = "Chrome", media = {}, ...rest} = {}) {
  return {
    isSecureContext: secure,
    document: {},
    navigator: {
      userAgent: agent,
      mediaDevices: media && {getUserMedia() {}, enumerateDevices: async () => devices, ...media},
    },
    ...rest,
  }
}

test("the button is for a page that can use a camera", async () => {
  assert.equal(await hasCamera(win()), true)
  assert.equal(await hasCamera(win({devices: [microphone]})), false)
  assert.equal(await hasCamera(win({devices: []})), false)
  assert.equal(await hasCamera(win({secure: false})), false)
  assert.equal(await hasCamera(win({media: null})), false)
  assert.equal(await hasCamera(win({media: {getUserMedia: undefined}})), false)
  assert.equal(await hasCamera(win({media: {enumerateDevices: undefined}})), false)
  assert.equal(await hasCamera(win({media: {enumerateDevices: async () => { throw new Error("no") }}})), false)
  const policy = allowed => ({document: {featurePolicy: {allowsFeature: name => name !== "camera" || allowed}}})
  assert.equal(await hasCamera(win(policy(false))), false)
  assert.equal(await hasCamera(win(policy(true))), true)
})

test("an app from before it handed over the camera shows no button", async () => {
  const app = version => win({agent: `Mozilla/5.0 (Linux; Android 17; wv) JosephAndroid/${version}`})
  assert.equal(await hasCamera(app("0.3.2")), false)
  assert.equal(await hasCamera(app("0.4.0")), true)
  assert.equal(await hasCamera(app("0.4.1")), true)
  assert.equal(await hasCamera(app("0.10.0")), true)
  assert.equal(await hasCamera(app("1.0.0")), true)
})

test("the decoder's script is added once, and asked for again after a failure", async () => {
  const scripts = []
  const page = {
    document: {
      createElement: () => ({remove() { this.gone = true }}),
      head: {append: script => scripts.push(script)},
    },
  }
  const first = loadDecoder("/assets/js/qr_decoder-1.js", page)
  assert.equal(scripts[0].src, "/assets/js/qr_decoder-1.js")
  scripts[0].onerror()
  await assert.rejects(first)
  assert.equal(scripts[0].gone, true)

  const second = loadDecoder("/assets/js/qr_decoder-1.js", page)
  page.JosephQR = {readQR: () => "x"}
  scripts[1].onload()
  assert.equal(await second, page.JosephQR.readQR)
  assert.equal(await loadDecoder("/assets/js/qr_decoder-1.js", page), page.JosephQR.readQR)
  assert.equal(scripts.length, 2)
})

const picture = {readyState: 4, videoWidth: 2560, videoHeight: 1440}
const canvasDoc = made => ({
  createElement() {
    const canvas = {
      getContext: () => ({
        drawImage() {},
        getImageData: (_x, _y, width, height) => ({width, height}),
      }),
    }
    made.push(canvas)
    return canvas
  },
})

function detector({formats = ["qr_code"], detect}) {
  return class {
    static getSupportedFormats = async () => formats
    detect = detect
  }
}

test("the browser's own detector is used where it reads QR codes, with nothing fetched", async () => {
  const load = () => assert.fail("fetched the decoder")
  const Detector = detector({detect: async () => [{rawValue: "a"}, {rawValue: "b"}]})
  const read = await openReader({Detector, load})
  assert.deepEqual(await read(picture), ["a", "b"])
  assert.deepEqual(await read({readyState: 0}), [])
})

test("the bundled decoder is used where it does not, on a picture brought down in size", async () => {
  for (const Detector of [undefined, detector({formats: ["ean_13"]}), detector({formats: []})]) {
    const seen = []
    const read = await openReader({
      Detector,
      doc: canvasDoc([]),
      load: async () => image => (seen.push(image), "text"),
    })
    assert.deepEqual(await read(picture), ["text"])
    assert.deepEqual(seen, [{width: 960, height: 540}])
  }
})

// The size is what limits how long the decoder can hold the page.
test("the bundled decoder gets no more pixels than PIXELS, whatever the picture's shape", async () => {
  let seen
  const read = await openReader({doc: canvasDoc([]), load: async () => image => ((seen = image), null)})
  for (const [videoWidth, videoHeight] of [[1280, 720], [720, 1280], [1280, 1280], [1920, 1440], [4032, 3024], [961, 541]]) {
    await read({readyState: 4, videoWidth, videoHeight})
    const {width, height} = seen
    assert.ok(width * height <= 960 * 540, `${videoWidth}x${videoHeight} read at ${width}x${height}`)
    assert.ok(width * height > 960 * 540 * 0.99, `${videoWidth}x${videoHeight} read at ${width}x${height}`)
    assert.ok(Math.abs(width / height - videoWidth / videoHeight) < 0.01)
  }
  // A smaller picture is read as it is.
  await read({readyState: 4, videoWidth: 640, videoHeight: 480})
  assert.deepEqual(seen, {width: 640, height: 480})
})

test("a login code a quarter of the picture's height is read at that size", () => {
  const modules = encodeQR(LINK, "raw", {border: 4})
  const [width, height, side] = [960, 540, 540 / 4]
  const data = new Uint8ClampedArray(width * height * 4).fill(70)
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      const row = modules[Math.floor((y * modules.length) / side)]
      const grey = row[Math.floor((x * row.length) / side)] ? 30 : 225
      const at = ((y + 200) * width + x + 400) * 4
      data.fill(grey, at, at + 3)
    }
  }
  assert.equal(readQR({width, height, data}), LINK)
})

test("a detector that breaks gives way to the bundled decoder", async () => {
  let loads = 0
  const read = await openReader({
    Detector: detector({detect: async () => { throw new Error("no Play services") }}),
    doc: canvasDoc([]),
    load: async () => (loads++, () => null),
  })
  assert.equal(loads, 0)
  assert.deepEqual(await read(picture), [])
  assert.deepEqual(await read(picture), [])
  assert.equal(loads, 1)
})

// Android's detector without its Google Play services module does this.
test("a detector that never answers gives way to the bundled decoder", {timeout: 5000}, async () => {
  let asked = 0
  const read = await openReader({
    Detector: detector({detect: () => (asked++, new Promise(() => {}))}),
    doc: canvasDoc([]),
    load: async () => () => "text",
    limit: 20,
  })
  assert.deepEqual(await read(picture), ["text"])
  assert.deepEqual(await read(picture), ["text"])
  assert.equal(asked, 1)
})

test("a detector that never says what it reads is passed over", {timeout: 5000}, async () => {
  class Detector {
    static getSupportedFormats() {
      return new Promise(() => {})
    }
  }
  const read = await openReader({Detector, doc: canvasDoc([]), load: async () => () => "text", limit: 20})
  assert.deepEqual(await read(picture), ["text"])
})

test("a detector that never finds anything gets the bundled decoder's help", async () => {
  let loads = 0
  const read = await openReader({
    Detector: detector({detect: async () => []}),
    doc: canvasDoc([]),
    load: async () => (loads++, () => "text"),
  })
  for (let i = 0; i < 8; i++) assert.deepEqual(await read(picture), [])
  assert.equal(loads, 0)
  // The ninth has it fetched, and does not wait for it.
  assert.deepEqual(await read(picture), [])
  await settle()
  assert.deepEqual(await read(picture), ["text"])
  assert.deepEqual(await read(picture), ["text"])
  assert.equal(loads, 1)
})

test("a decoder that cannot be fetched does not stop a detector that works", async () => {
  let loads = 0
  let looks = 0
  const {scan, states, found, tick} = setUp({
    video: {...picture, play: async () => {}},
    openReader: () =>
      openReader({
        Detector: detector({detect: async () => (++looks === 30 ? [{rawValue: "good"}] : [])}),
        load: async () => {
          loads++
          throw new Error("offline")
        },
      }),
  })
  await scan.start()
  await settle()
  for (let i = 0; i < 30; i++) await tick()
  assert.deepEqual(states, ["starting", "looking", "found"])
  assert.deepEqual(found, [["the login", false]])
  // After 8 pictures and 16 more, and not at each one.
  assert.equal(loads, 2)
})

test("a decoder that is slow to come does not hold up the detector", {timeout: 5000}, async () => {
  let looks = 0
  const read = await openReader({
    Detector: detector({detect: async () => (++looks === 12 ? [{rawValue: "a"}] : [])}),
    load: () => new Promise(() => {}),
  })
  for (let i = 0; i < 11; i++) assert.deepEqual(await read(picture), [])
  assert.deepEqual(await read(picture), ["a"])
})

test("with no detector left, a decoder that cannot be fetched is an error", async () => {
  const read = await openReader({
    Detector: detector({detect: async () => { throw new Error("no Play services") }}),
    load: async () => { throw new Error("offline") },
  })
  await assert.rejects(read(picture), /offline/)
})

test("a detector that has found something is left to it", async () => {
  const answers = [[{rawValue: "a"}]]
  const read = await openReader({
    Detector: detector({detect: async () => answers.shift() ?? []}),
    load: () => assert.fail("the decoder is not needed"),
  })
  assert.deepEqual(await read(picture), ["a"])
  for (let i = 0; i < 20; i++) assert.deepEqual(await read(picture), [])
})

// A camera's stream that knows whether it is on.
function fakeStream() {
  const track = Object.assign(new EventTarget(), {
    on: true,
    stop() { this.on = false },
  })
  return {track, getTracks: () => [track]}
}

const settle = () => new Promise(resolve => setTimeout(resolve, 5))

function setUp({texts = [], ...parts} = {}) {
  const states = []
  const found = []
  const streams = []
  const later = []
  const video = {play: async () => {}, srcObject: null}
  const scan = scanner({
    video,
    openCamera: async () => {
      const stream = fakeStream()
      streams.push(stream)
      return stream
    },
    openReader: async () => async () => texts.shift() ?? [],
    judge: text => (text === "good" ? {login: "the login"} : {problem: "other"}),
    show: state => states.push(state),
    found: login => found.push([login, streams.at(-1).track.on]),
    clock: {setTimeout: next => later.push(next), clearTimeout: () => later.splice(0)},
    ...parts,
  })
  // Runs the wait before the next picture.
  const tick = async () => {
    later.shift()?.()
    await settle()
  }
  return {scan, video, states, found, streams, later, tick}
}

test("the camera is let go before a login is handed on, which happens once", async () => {
  const {scan, video, states, found, streams, later, tick} = setUp({texts: [[], ["bad"], ["bad", "good"], ["good"]]})
  await scan.start()
  await settle()
  assert.deepEqual(states, ["starting", "looking"])
  assert.equal(streams[0].track.on, true)
  assert.equal(video.srcObject, streams[0])
  await tick()
  assert.equal(states.at(-1), "other")
  assert.equal(streams[0].track.on, true)
  await tick()
  assert.equal(states.at(-1), "found")
  assert.deepEqual(found, [["the login", false]])
  assert.equal(video.srcObject, null)
  assert.equal(later.length, 0)
})

test("the camera is let go when the scanner stops, and nothing is read after", async () => {
  const {scan, video, found, streams, later} = setUp({texts: [[], ["good"]]})
  await scan.start()
  await settle()
  scan.stop()
  assert.equal(streams[0].track.on, false)
  assert.equal(video.srcObject, null)
  assert.equal(later.length, 0)
  assert.deepEqual(found, [])
})

test("a login read as the scanner stops is dropped", async () => {
  let answer
  const {scan, found, streams} = setUp({
    openReader: async () => () => new Promise(resolve => (answer = resolve)),
  })
  await scan.start()
  await settle()
  scan.stop()
  answer(["good"])
  await settle()
  assert.deepEqual(found, [])
  assert.equal(streams[0].track.on, false)
})

test("a camera that comes after the scanner stopped is let go at once", async () => {
  const stream = fakeStream()
  let give
  const {scan, video, states} = setUp({openCamera: () => new Promise(resolve => (give = resolve))})
  const started = scan.start()
  scan.stop()
  give(stream)
  await started
  assert.equal(stream.track.on, false)
  assert.equal(video.srcObject, null)
  assert.deepEqual(states, ["starting"])
})

test("the camera is let go when the page is hidden, also while it was being asked for", async () => {
  const first = setUp()
  await first.scan.start()
  first.scan.hide()
  assert.equal(first.streams[0].track.on, false)
  assert.equal(first.states.at(-1), "hidden")

  const second = setUp({hidden: () => true})
  await second.scan.start()
  assert.equal(second.streams[0].track.on, false)
  assert.equal(second.states.at(-1), "hidden")

  // Android's question about the camera can hide the page. There is no
  // camera yet, so the scanner waits for the answer.
  let give
  const third = setUp({openCamera: () => new Promise(resolve => (give = resolve))})
  third.scan.start()
  third.scan.hide()
  const stream = fakeStream()
  give(stream)
  await settle()
  assert.equal(third.states.at(-1), "looking")
  assert.equal(stream.track.on, true)
  third.scan.stop()
})

test("starting again lets go of the camera from before", async () => {
  const {scan, streams} = setUp()
  await scan.start()
  await scan.start()
  assert.deepEqual(streams.map(stream => stream.track.on), [false, true])
  scan.stop()
})

test("the camera is let go when something goes wrong", async () => {
  const noPicture = setUp()
  noPicture.video.play = async () => { throw new Error("no") }
  await noPicture.scan.start()
  assert.equal(noPicture.states.at(-1), "failed")
  assert.equal(noPicture.streams[0].track.on, false)

  const noDecoder = setUp({openReader: async () => { throw new Error("offline") }})
  await noDecoder.scan.start()
  assert.equal(noDecoder.states.at(-1), "unloaded")
  assert.equal(noDecoder.streams[0].track.on, false)

  const lateDecoder = setUp({openReader: async () => async () => { throw new Error("offline") }})
  await lateDecoder.scan.start()
  await settle()
  assert.equal(lateDecoder.states.at(-1), "unloaded")
  assert.equal(lateDecoder.streams[0].track.on, false)

  const refused = setUp({
    openCamera: async () => { throw Object.assign(new Error("x"), {name: "NotAllowedError"}) },
  })
  await refused.scan.start()
  assert.equal(refused.states.at(-1), "refused")
})

test("a camera that is unplugged ends the scan", async () => {
  const {scan, states, streams} = setUp()
  await scan.start()
  streams[0].track.dispatchEvent(new Event("ended"))
  assert.equal(states.at(-1), "ended")
  assert.equal(streams[0].track.on, false)
})
