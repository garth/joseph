// "Scan QR code" on the login page: reads the QR code `joseph login` draws
// in the terminal with the device's camera, and logs in with it. It matters
// most in an installed app, which a link scanned with the phone's own
// camera does not log in, since that opens in the browser.
//
// The pictures are read here, on the device, and thrown away. Nothing in
// them leaves it but a login code, which goes to this server in the form a
// typed code goes in (POST /login/code), so the server's limits, the five
// minutes and the single use hold as they do for typing.
//
// What a QR code says is anybody's text. parseLogin takes two things only,
// a login link for the address this page is at and a code as `joseph login`
// prints it, and what is sent is put together again from the token alone.
// The page never opens an address it has read.
//
// The camera is on only while the dialog looks for a code. It is let go
// when one is found, when the dialog closes, when the page goes out of
// sight or is left, and when a camera arrives after any of those.
//
// parseLogin, cameraProblem, hasCamera, openReader and scanner need no page
// and are tested in node (assets/test/login_scan.test.mjs). The dialog is
// tested in browsers with a camera that shows a real code
// (assets/test/login_scan_dom.test.mjs).

import {appSince, inApp} from "./android.js"
import {layer} from "./viewers.js"

// The Android app hands the camera to its pages from this version on.
const APP_CAMERA_SINCE = [0, 4, 0]

// The wait between two pictures, in milliseconds.
const EVERY = 120

// How many pixels the bundled decoder is given at most: a 1280x720 picture
// is read at 960x540. The decoder always finishes a picture and holds the
// page while it does, so its size is what limits the time. A picture made
// to be slow, full of the smallest corner marks, took 87 ms at 960x540 on
// a desktop and about 120 ms as a square of as many pixels, against 260 ms
// at 1280x720 and over a second at 1280x1280. A login code a quarter of the
// picture's height is still read.
const PIXELS = 960 * 540

// How many pictures the browser's own detector may find nothing in before
// the bundled decoder looks at them as well.
const EMPTY = 8

// How long the browser's own detector may take over an answer, in
// milliseconds, before it counts as broken.
const ANSWER_WITHIN = 2000

// What Joseph.Auth.create_login_link/1 makes: a token of 43 characters in
// a link, and a code of two fours from the digits and the capitals without
// I, L, O and U. The host part takes no user name, backslash or white space,
// which URL would otherwise accept or quietly mend.
const LINK = /^(https?:\/\/[^\/\\\s?#@]+)\/login\/link\/([A-Za-z0-9_-]{43})$/i
const CODE = /^[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}$/

// What a scanned `text` is on a page at `origin`: {login} with what to send
// to the server, or {problem}, "elsewhere" for a login link to another
// address and "other" for anything else.
export function parseLogin(text, origin) {
  if (typeof text !== "string") return {problem: "other"}
  if (CODE.test(text)) return {login: text}
  const link = LINK.exec(text)
  // The path is the server's own, so it counts only as it is written.
  if (!link || !text.endsWith(`/login/link/${link[2]}`)) return {problem: "other"}
  let from
  try {
    from = new URL(link[1]).origin
  } catch (_error) {
    return {problem: "other"}
  }
  return from === origin ? {login: `/login/link/${link[2]}`} : {problem: "elsewhere"}
}

// Which of the dialog's states tells of an error from getUserMedia.
export function cameraProblem(error) {
  switch (error?.name) {
    case "NotAllowedError":
    case "SecurityError":
      return "refused"
    case "NotFoundError":
    case "OverconstrainedError":
      return "none"
    case "NotReadableError":
    case "AbortError":
      return "busy"
    default:
      return "failed"
  }
}

// Whether this page can use a camera: a secure page, a browser that has the
// calls, a camera in the device's list, nothing on the way that forbids it
// (a Permissions-Policy header), and an app that hands it over. The list
// names no camera before the user has allowed one, but says there is one.
export async function hasCamera(win = window) {
  const devices = win.navigator.mediaDevices
  if (!win.isSecureContext || !devices?.getUserMedia || !devices.enumerateDevices) return false
  if (win.document.featurePolicy?.allowsFeature?.("camera") === false) return false
  const agent = win.navigator.userAgent
  if (inApp(agent) && !appSince(APP_CAMERA_SINCE, agent)) return false
  try {
    return (await devices.enumerateDevices()).some(device => device.kind === "videoinput")
  } catch (_error) {
    return false
  }
}

// Adds the decoder's script to the page and answers its read function. A
// script that failed is asked for afresh the next time, which import()
// does not do in every browser.
export function loadDecoder(address, win = window) {
  if (win.JosephQR) return Promise.resolve(win.JosephQR.readQR)
  return new Promise((resolve, reject) => {
    const script = win.document.createElement("script")
    const failed = () => {
      script.remove()
      reject(new Error("The QR decoder did not load"))
    }
    script.src = address
    script.onload = () => (win.JosephQR ? resolve(win.JosephQR.readQR) : failed())
    script.onerror = failed
    win.document.head.append(script)
  })
}

// The answer of `promise`, or an error when it has none after `limit`
// milliseconds.
function within(limit, promise) {
  let timer
  const late = new Promise((_resolve, reject) => {
    timer = setTimeout(() => reject(new Error("No answer in time")), limit)
  })
  return Promise.race([promise, late]).finally(() => clearTimeout(timer))
}

// The browser's own detector, when it has one that reads QR codes.
async function ownDetector(Detector, limit) {
  if (typeof Detector !== "function") return null
  try {
    const formats = await within(limit, Detector.getSupportedFormats())
    return formats.includes("qr_code") ? new Detector({formats: ["qr_code"]}) : null
  } catch (_error) {
    return null
  }
}

// Answers a function that reads the QR codes in a video's picture, as a
// list of texts: with the browser's own detector, or with the decoder
// `load` fetches. Android's detector is a part of Google Play services that
// a phone may not have. It can then break, or give no answer within `limit`
// milliseconds, and give way to the decoder for the rest of the scan. Or it
// can say of every picture that there is no code in it, as a WebView's
// does. So until the detector has found something, the decoder looks as
// well once EMPTY pictures have had nothing.
//
// The decoder is fetched while the detector goes on looking. If it cannot
// be had, the detector is still there, so the scan goes on and the fetch is
// tried again after twice as many pictures. Only when there is no detector
// left does the failure end the scan.
export async function openReader({Detector, load, doc = globalThis.document, limit = ANSWER_WITHIN}) {
  let readQR = null
  let canvas = null
  let loading = null
  let empty = 0
  let patience = EMPTY
  let proven = false

  const fetchDecoder = () =>
    (loading ??= load().then(
      read => (readQR = read),
      error => {
        loading = null
        empty = 0
        patience *= 2
        throw error
      },
    ))

  const bundled = async video => {
    if (!readQR) await fetchDecoder()
    const scale = Math.min(1, Math.sqrt(PIXELS / (video.videoWidth * video.videoHeight)))
    canvas ??= doc.createElement("canvas")
    const width = Math.floor(video.videoWidth * scale)
    const height = Math.floor(video.videoHeight * scale)
    if (canvas.width !== width) canvas.width = width
    if (canvas.height !== height) canvas.height = height
    const pen = canvas.getContext("2d", {willReadFrequently: true})
    pen.drawImage(video, 0, 0, width, height)
    const text = readQR(pen.getImageData(0, 0, width, height))
    return text === null ? [] : [text]
  }

  let own = await ownDetector(Detector, limit)
  if (!own) await fetchDecoder()

  return async video => {
    // No picture has come from the camera yet.
    if (video.readyState < 2 || !video.videoWidth) return []
    if (own) {
      try {
        const texts = (await within(limit, own.detect(video))).map(found => found.rawValue)
        if (texts.length > 0) proven = true
        if (proven || ++empty <= patience) return texts
        if (!readQR) {
          fetchDecoder().catch(() => {})
          return texts
        }
      } catch (_error) {
        own = null
      }
    }
    return bundled(video)
  }
}

const letGo = stream => stream.getTracks().forEach(track => track.stop())

// Runs the camera and looks for a login in its pictures.
//
//   video        where the camera's pictures go
//   openCamera   asks for the camera, answers a promise of its stream
//   openReader   answers a promise of the function above
//   judge        parseLogin for this page
//   show         hears each state (the keys of MESSAGES)
//   found        hears the login, once, with the camera let go
//   hidden       whether the page is out of sight
//
// Every start and stop begins a new run, and what an older run was still
// waiting for (the camera above all) is let go when it comes.
export function scanner({video, openCamera, openReader, judge, show, found, hidden = () => false, clock = globalThis}) {
  let run = 0
  let stream = null
  let timer = null

  const stop = () => {
    run += 1
    clock.clearTimeout(timer)
    timer = null
    if (!stream) return
    letGo(stream)
    stream = null
    video.srcObject = null
  }

  const give = state => {
    stop()
    show(state)
  }

  const start = async () => {
    stop()
    const mine = run
    const over = () => mine !== run
    show("starting")
    // The decoder can be on its way while the user answers about the camera.
    const opening = openReader()
    opening.catch(() => {})

    let camera
    try {
      camera = await openCamera()
    } catch (error) {
      if (!over()) give(cameraProblem(error))
      return
    }
    if (over()) return letGo(camera)
    stream = camera
    if (hidden()) return give("hidden")
    // Only the camera itself ends a track; stop() does not say so.
    camera.getTracks().forEach(track => {
      track.addEventListener("ended", () => over() || give("ended"))
    })

    try {
      video.srcObject = camera
      await video.play()
    } catch (_error) {
      if (!over()) give("failed")
      return
    }

    let read
    try {
      read = await opening
    } catch (_error) {
      if (!over()) give("unloaded")
      return
    }
    if (over()) return
    show("looking")

    const look = async () => {
      let texts
      try {
        texts = await read(video)
      } catch (_error) {
        // Only a decoder fetched late, with no detector left, fails here.
        if (!over()) give("unloaded")
        return
      }
      if (over()) return
      const verdicts = texts.map(judge)
      const good = verdicts.find(({login}) => login)
      if (good) {
        give("found")
        found(good.login)
        return
      }
      if (verdicts.length > 0) show(verdicts[0].problem)
      timer = clock.setTimeout(look, EVERY)
    }
    look()
  }

  return {
    start,
    stop,
    // The page has gone out of sight. While the browser or Android still
    // asks about the camera there is none to let go, and start() looks at
    // `hidden` when it comes.
    hide() {
      if (stream) give("hidden")
    },
  }
}

const REFUSED = {
  app: "Joseph may not use the camera. Allow it for Joseph in the phone's settings and try again, or type the code.",
  browser: "The camera is not allowed here. Allow it for this site in the browser and try again, or type the code.",
}

export const MESSAGES = {
  starting: "Starting the camera. Allow it if you are asked.",
  looking: "Looking for a QR code…",
  found: "Code read. Logging in…",
  other: "That is not a Joseph login. Scan the QR code that joseph login shows.",
  elsewhere: "That login link is for another address, not the one this page is at. Type the short code instead.",
  refused: REFUSED.browser,
  none: "No camera was found. Type the code instead.",
  busy: "The camera is in use by another app. Close that app and try again, or type the code.",
  failed: "The camera did not start. Try again, or type the code.",
  ended: "The camera stopped. Try again, or type the code.",
  hidden: "The camera was turned off because the page was out of sight.",
  unloaded: "The scanner did not load. Check the connection and try again, or type the code.",
}

// The states in which the camera is off and "Try again" is offered.
const STOPPED = new Set(["refused", "none", "busy", "failed", "ended", "hidden", "unloaded"])

// Wires up the login page's #scan-dialog and shows the button that opens it
// where there is a camera. Answers a function that undoes it, for the tests.
export function installLoginScan(dialog, {win = window, load = () => loadDecoder(dialog.dataset.decoder, win)} = {}) {
  const doc = win.document
  const offer = doc.getElementById("scan-offer")
  const open = doc.getElementById("scan-open")
  const cancel = doc.getElementById("scan-cancel")
  const retry = doc.getElementById("scan-retry")
  const status = doc.getElementById("scan-status")
  const video = doc.getElementById("scan-video")
  const form = doc.getElementById("scan-form")
  const code = doc.getElementById("scan-code")
  let release = null

  const show = state => {
    const message = state === "refused" && inApp(win.navigator.userAgent) ? REFUSED.app : MESSAGES[state]
    const stopped = STOPPED.has(state)
    dialog.dataset.state = state
    // The same words are not said again for each picture of the same code.
    if (status.textContent !== message) status.textContent = message
    // The focus must not go with the button it is on.
    if (!stopped && doc.activeElement === retry) cancel.focus()
    retry.hidden = !stopped
  }

  const scan = scanner({
    video,
    openCamera: async () => {
      const stream = await win.navigator.mediaDevices.getUserMedia({
        audio: false,
        video: {facingMode: {ideal: "environment"}, width: {ideal: 1280}, height: {ideal: 720}},
      })
      // A camera that faces the user is shown as a mirror, or aiming is
      // back to front. A computer's camera often does not say, and does.
      const facing = stream.getVideoTracks()[0]?.getSettings?.().facingMode
      const mirror = facing === "user" || (!facing && win.matchMedia("(pointer: fine)").matches)
      dialog.toggleAttribute("data-mirror", mirror)
      return stream
    },
    openReader: () => openReader({Detector: win.BarcodeDetector, load, doc}),
    judge: text => parseLogin(text, win.location.origin),
    show,
    found: login => {
      code.value = login
      form.submit()
      // The form has taken it. Nothing is left for a page the browser
      // keeps for its Back button.
      code.value = ""
    },
    hidden: () => doc.hidden,
  })

  const close = () => {
    scan.stop()
    release?.()
    release = null
    if (dialog.open) dialog.close()
  }

  const onOpen = () => {
    if (dialog.open) return
    dialog.showModal()
    release = layer(close)
    cancel.focus()
    scan.start()
  }

  // A click on the dimmed page lands on the dialog itself, outside its box.
  const onClick = event => {
    if (event.target !== dialog) return
    const box = dialog.getBoundingClientRect()
    const inside =
      event.clientX >= box.left && event.clientX <= box.right &&
      event.clientY >= box.top && event.clientY <= box.bottom
    if (!inside) close()
  }

  const onVisibility = () => doc.hidden && scan.hide()

  // A camera can be plugged in, or taken out, while the page is open.
  let gone = false
  const check = async () => {
    const usable = await hasCamera(win)
    if (!gone) offer.hidden = !usable
  }

  open.addEventListener("click", onOpen)
  cancel.addEventListener("click", close)
  retry.addEventListener("click", scan.start)
  dialog.addEventListener("click", onClick)
  // However it closed: Escape and a phone's back gesture come only here.
  dialog.addEventListener("close", close)
  doc.addEventListener("visibilitychange", onVisibility)
  win.addEventListener("pagehide", close)
  win.navigator.mediaDevices?.addEventListener?.("devicechange", check)
  check()

  return () => {
    gone = true
    close()
    open.removeEventListener("click", onOpen)
    cancel.removeEventListener("click", close)
    retry.removeEventListener("click", scan.start)
    dialog.removeEventListener("click", onClick)
    dialog.removeEventListener("close", close)
    doc.removeEventListener("visibilitychange", onVisibility)
    win.removeEventListener("pagehide", close)
    win.navigator.mediaDevices?.removeEventListener?.("devicechange", check)
  }
}
