// The QR scanner on the login page (assets/js/login_scan.js) in real
// browsers, with a camera that shows a real QR code: the one `joseph login`
// draws for a made-up link (fixtures/login_qr.txt, which
// test/joseph/auth_qr_test.exs keeps as Joseph.Auth.QR draws it).
//
// How much is real depends on the browser:
//
//   Chromium  takes a film as its camera, so all of it is.
//   Firefox   cannot, so its getUserMedia is replaced with a stream of a
//             canvas that the code is drawn on. The video that plays it and
//             all after that is real.
//   WebKit    crashes on a stream in Playwright's build for Linux, so its
//             stream and its video are made up as well, and the canvas goes
//             to the decoder. That leaves the dialog, the decoder and the
//             form.
//
// A phone's camera, Safari's video and the questions Android and iOS ask
// about the camera are not tested here.
//
// It needs playwright-core in dev/screenshots/node_modules (`npm install
// --prefix dev/screenshots`). The browsers are the newest Playwright has
// installed in ~/.cache/ms-playwright, or CHROMIUM_PATH, FIREFOX_PATH and
// WEBKIT_PATH. One that is missing is skipped, saying why, and so is a
// Firefox of another release than playwright-core's, which it cannot drive.
import {describe, test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync} from "node:fs"
import {homedir, tmpdir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"
import {encodeQR} from "../vendor/qr/index.js"

const root = fileURLToPath(new URL("../..", import.meta.url))
const assets = join(root, "assets")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")
const cache = join(homedir(), ".cache", "ms-playwright")

function newest(prefix, ...rest) {
  if (!existsSync(cache)) return null
  return (
    readdirSync(cache)
      .filter(name => new RegExp(`^${prefix}-\\d+$`).test(name))
      .sort((a, b) => Number(b.split("-")[1]) - Number(a.split("-")[1]))
      .map(name => join(cache, name, ...rest))
      .find(existsSync) || null
  )
}

const BROWSERS = [
  ["chromium", process.env.CHROMIUM_PATH || newest("chromium", "chrome-linux64", "chrome"), "no Chromium found; set CHROMIUM_PATH"],
  ["firefox", process.env.FIREFOX_PATH || newest("firefox", "firefox", "firefox"), "no Firefox found; run playwright install firefox"],
  ["webkit", process.env.WEBKIT_PATH || newest("webkit", "pw_run.sh"), "no WebKit found; run playwright install webkit"],
]

// Whether playwright-core was made for the Firefox at `path`.
function drives(path) {
  const {browsers} = JSON.parse(readFileSync(join(driver, "..", "browsers.json"), "utf8"))
  const {revision} = browsers.find(({name}) => name === "firefox")
  return Boolean(process.env.FIREFOX_PATH) || path.includes(`firefox-${revision}`)
}

function reasonToSkip(name, path, why) {
  if (!existsSync(driver)) return "playwright-core is not installed in dev/screenshots"
  if (!path) return why
  if (name === "firefox" && !drives(path)) return "playwright-core is not the release this Firefox came with"
  return false
}

const ORIGIN = "https://joseph.test"
const TOKEN = "MadeUpTokenForTheTests-0123456789_abcdefghi"

// The dark and light modules of the code as the terminal shows it, its two
// rows to a line taken apart again.
function terminalCode() {
  const rows = []
  for (const line of readFileSync(join(assets, "test", "fixtures", "login_qr.txt"), "utf8").trimEnd().split("\n")) {
    const cells = [...line.replace(/\x1b\[[0-9;]*m/g, "")]
    rows.push(cells.map(cell => cell === "█" || cell === "▀"), cells.map(cell => cell === "█" || cell === "▄"))
  }
  return rows
}

const code = text => encodeQR(text, "raw", {border: 4})

const WIDTH = 640
const HEIGHT = 480

// A camera's picture of a code, in greys: 0 to 255, a row after a row.
function picture(modules) {
  const side = 400
  const grey = Buffer.alloc(WIDTH * HEIGHT, 70)
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      const dark = modules[Math.floor((y * modules.length) / side)][Math.floor((x * modules[0].length) / side)]
      grey[(y + 40) * WIDTH + x + 120] = dark ? 30 : 225
    }
  }
  return grey
}

// A film of one picture, in the form Chromium takes as a camera.
function film(modules) {
  const colours = Buffer.alloc((WIDTH * HEIGHT) / 2, 128)
  const frame = Buffer.concat([Buffer.from("FRAME\n"), picture(modules), colours])
  return Buffer.concat([Buffer.from(`YUV4MPEG2 W${WIDTH} H${HEIGHT} F10:1 Ip A1:1 C420mpeg2\n`), frame, frame])
}

const PAGE = `<!doctype html>
<html><head><title>Log in</title></head><body>
<div id="scan-offer" hidden><button id="scan-open" type="button">Scan QR code</button></div>
<input id="login-code" name="login[code]">
<dialog id="scan-dialog" aria-labelledby="scan-title">
  <h2 id="scan-title">Scan the QR code</h2>
  <video id="scan-video" playsinline muted></video>
  <p id="scan-status" role="status"></p>
  <button id="scan-cancel" type="button">Cancel</button>
  <button id="scan-retry" type="button" hidden>Try again</button>
  <form id="scan-form" action="/login/code" method="post" hidden>
    <input type="hidden" name="_csrf_token" value="csrf">
    <input id="scan-code" name="login[code]" type="hidden" autocomplete="off">
  </form>
</dialog>
<script type="module">
  import {installLoginScan} from "/js/login_scan.js"
  window.loads = 0
  const load = async () => {
    window.loads += 1
    return (await import("/js/qr_decoder.js")).readQR
  }
  window.uninstall = installLoginScan(document.getElementById("scan-dialog"), {load})
  window.ready = true
</script>
</body></html>`

// Keeps every camera the page is given, so that a test can see whether it
// is on. `drawn` is a code to show through a canvas, for a browser with no
// camera of its own, and `playsNothing` says its video plays no stream
// either; `error` is a name for getUserMedia to fail with.
function watchCamera({drawn, playsNothing, error, cameras}) {
  window.streams = []
  const devices = navigator.mediaDevices
  const real = devices.getUserMedia.bind(devices)
  devices.getUserMedia = async wanted => {
    window.wanted = wanted
    if (error) throw new DOMException("made up", error)
    let stream
    if (drawn) {
      const canvas = document.createElement("canvas")
      canvas.width = 640
      canvas.height = 480
      const pen = canvas.getContext("2d")
      const side = 400 / drawn.length
      const draw = () => {
        pen.fillStyle = "#464646"
        pen.fillRect(0, 0, 640, 480)
        drawn.forEach((row, y) =>
          row.forEach((dark, x) => {
            pen.fillStyle = dark ? "#1e1e1e" : "#e1e1e1"
            pen.fillRect(120 + Math.floor(x * side), 40 + Math.floor(y * side), Math.ceil(side), Math.ceil(side))
          }),
        )
      }
      draw()
      setInterval(draw, 50)
      if (playsNothing) {
        const track = Object.assign(new EventTarget(), {
          readyState: "live",
          stop() { this.readyState = "ended" },
          getSettings: () => ({}),
        })
        stream = {getTracks: () => [track], getVideoTracks: () => [track]}
        const video = document.getElementById("scan-video")
        Object.defineProperties(video, {
          srcObject: {value: null, writable: true, configurable: true},
          readyState: {value: 4, configurable: true},
          videoWidth: {value: 640, configurable: true},
          videoHeight: {value: 480, configurable: true},
          play: {value: async () => {}, configurable: true},
        })
        const {drawImage} = CanvasRenderingContext2D.prototype
        CanvasRenderingContext2D.prototype.drawImage = function (source, ...rest) {
          return drawImage.call(this, source === video ? canvas : source, ...rest)
        }
      } else {
        stream = canvas.captureStream(20)
      }
    } else {
      stream = await real(wanted)
    }
    window.streams.push(stream)
    return stream
  }
  if (cameras !== undefined) {
    devices.enumerateDevices = async () => Array(cameras).fill({kind: "videoinput", label: ""})
  }
}

async function open(t, [name, executablePath], {shows = terminalCode(), error, cameras, press = true} = {}) {
  const lib = await import(pathToFileURL(driver).href)
  const args = []
  if (name === "chromium") {
    const folder = mkdtempSync(join(tmpdir(), "joseph-camera-"))
    t.after(() => rmSync(folder, {recursive: true, force: true}))
    writeFileSync(join(folder, "camera.y4m"), film(shows))
    args.push(
      "--use-fake-ui-for-media-stream",
      "--use-fake-device-for-media-stream",
      `--use-file-for-fake-video-capture=${join(folder, "camera.y4m")}`,
    )
  }
  const browser = await lib[name].launch({executablePath, args})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(10_000)
  const seen = {posts: [], requests: []}
  await page.route("**/*", route => {
    const request = route.request()
    const url = new URL(request.url())
    seen.requests.push(`${request.method()} ${request.url()}`)
    if (url.origin === ORIGIN) {
      if (url.pathname === "/login" && request.method() === "GET") {
        return route.fulfill({contentType: "text/html", body: PAGE})
      }
      if (url.pathname === "/login/code" && request.method() === "POST") {
        seen.posts.push(Object.fromEntries(new URLSearchParams(request.postData())))
        return route.fulfill({contentType: "text/html", body: "<p id=in>In</p>"})
      }
      const file = join(assets, ...url.pathname.split("/"))
      if (/^\/(js|vendor)\//.test(url.pathname) && existsSync(file)) {
        return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
      }
    }
    return route.fulfill({status: 404, body: ""})
  })
  // Neither has a camera on a test machine; Chromium has the film.
  const drawn = name === "chromium" ? null : shows
  await page.addInitScript(watchCamera, {drawn, playsNothing: name === "webkit", error, cameras: cameras ?? (drawn ? 1 : undefined)})
  await page.goto(`${ORIGIN}/login`)
  await page.waitForFunction(() => window.ready)
  if (press) await page.click("#scan-open")
  return {page, seen}
}

const state = (page, wanted) =>
  page.waitForFunction(name => document.getElementById("scan-dialog").dataset.state === name, wanted)
const cameraOn = page =>
  page.evaluate(() => window.streams.some(stream => stream.getTracks().some(track => track.readyState === "live")))
const dialogOpen = page => page.evaluate(() => document.getElementById("scan-dialog").open)
const focused = page => page.evaluate(() => document.activeElement?.id)
const says = page => page.textContent("#scan-status")

for (const browser of BROWSERS) {
  const [name, path, why] = browser
  const skip = reasonToSkip(name, path, why)

  // Three at a time, as each starts a browser of its own.
  describe(name, {concurrency: 3}, () => {
    test(`the code joseph login shows is read and sent as a typed code is`, {skip}, async t => {
      const {page, seen} = await open(t, browser)
      await page.waitForSelector("#in")
      assert.deepEqual(seen.posts, [{_csrf_token: "csrf", "login[code]": `/login/link/${TOKEN}`}])
      assert.equal(page.url(), `${ORIGIN}/login/code`)
      // The code is in no address, and nothing went anywhere else.
      assert.deepEqual(seen.requests.filter(line => line.includes(TOKEN) || !line.includes(` ${ORIGIN}/`)), [])
    })

    test(`a code for another address is refused, and never opened`, {skip}, async t => {
      const {page, seen} = await open(t, browser, {shows: code(`https://elsewhere.test/login/link/${TOKEN}`)})
      await state(page, "elsewhere")
      assert.equal(await cameraOn(page), true)
      assert.equal(page.url(), `${ORIGIN}/login`)
      assert.deepEqual(seen.posts, [])
      assert.deepEqual(seen.requests.filter(line => line.includes("elsewhere")), [])
      assert.ok(!(await page.content()).includes(TOKEN))
      assert.ok(!(await says(page)).includes("elsewhere.test"))
    })

    test(`a code that is no login says so, and the scanner goes on looking`, {skip}, async t => {
      const {page, seen} = await open(t, browser, {shows: code("javascript:alert(document.domain)")})
      await state(page, "other")
      assert.match(await says(page), /not a Joseph login/)
      assert.ok(!(await page.content()).includes("alert(document"))
      assert.deepEqual(seen.posts, [])
      assert.equal(await cameraOn(page), true)
    })

    test(`the camera goes off with Cancel, Escape and a click outside`, {skip}, async t => {
      const {page} = await open(t, browser, {shows: code("hello")})
      // The rear camera is asked for, and never the microphone.
      assert.deepEqual(
        await page.evaluate(() => [window.wanted.video.facingMode, window.wanted.audio]),
        [{ideal: "environment"}, false],
      )
      const ways = [
        () => page.click("#scan-cancel"),
        () => page.keyboard.press("Escape"),
        () => page.mouse.click(3, 3),
      ]
      for (const [index, close] of ways.entries()) {
        if (index > 0) await page.click("#scan-open")
        await state(page, "other")
        assert.equal(await cameraOn(page), true)
        assert.equal(await focused(page), "scan-cancel")
        await close()
        // Escape closes the dialog a moment before its close event comes.
        await page.waitForFunction(() => !document.getElementById("scan-dialog").open)
        await page.waitForFunction(() => window.streams.at(-1).getTracks().every(track => track.readyState === "ended"))
        assert.equal(await page.evaluate(() => document.getElementById("scan-video").srcObject), null)
        assert.equal(await focused(page), "scan-open")
      }
    })

    test(`the camera goes off when the page is hidden or left`, {skip}, async t => {
      const {page} = await open(t, browser, {shows: code("hello")})
      await state(page, "other")
      // A tab in the background cannot be had here, so the page is told it is one.
      await page.evaluate(() => {
        Object.defineProperty(document, "hidden", {configurable: true, get: () => true})
        document.dispatchEvent(new Event("visibilitychange"))
      })
      await state(page, "hidden")
      assert.equal(await cameraOn(page), false)
      await page.evaluate(() => delete document.hidden)
      await page.click("#scan-retry")
      await state(page, "other")
      assert.equal(await cameraOn(page), true)
      assert.equal(await focused(page), "scan-cancel")
      await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent("pagehide")))
      assert.equal(await cameraOn(page), false)
      assert.equal(await dialogOpen(page), false)
    })

    test(`a camera that cannot be had says why and offers another try`, {skip}, async t => {
      for (const [error, wanted, words] of [
        ["NotAllowedError", "refused", /not allowed/],
        ["NotFoundError", "none", /No camera/],
        ["NotReadableError", "busy", /in use/],
      ]) {
        const {page} = await open(t, browser, {error})
        await state(page, wanted)
        assert.match(await says(page), words)
        assert.equal(await page.isVisible("#scan-retry"), true)
      }
    })

    test(`there is no button without a camera`, {skip}, async t => {
      const {page} = await open(t, browser, {cameras: 0, press: false})
      // Long enough for the list of devices to have been asked for.
      await page.evaluate(() => navigator.mediaDevices.enumerateDevices().then(() => new Promise(requestAnimationFrame)))
      assert.equal(await page.isVisible("#scan-open"), false)
      // And one that is plugged in brings it.
      await page.evaluate(() => {
        navigator.mediaDevices.enumerateDevices = async () => [{kind: "videoinput", label: ""}]
        navigator.mediaDevices.dispatchEvent(new Event("devicechange"))
      })
      await page.waitForSelector("#scan-open", {state: "visible"})
      // The decoder has not been fetched for a scanner nobody opened.
      assert.equal(await page.evaluate(() => window.loads), 0)
    })
  })
}
