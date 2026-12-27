// The Android app (android/ in the repository) shows these pages in a
// WebView and gives them window.JosephAndroid, on the server's own pages
// and nowhere else. Messages go both ways through it as JSON text. In a
// browser there is no such object and nothing here does anything.
//
// It carries what another app shared to Joseph, which the app keeps until
// a page takes it, the end of a touch the page has lost, the Back button,
// which closes whatever is open over the page (a viewer, an overlay, the
// menu) before it leaves the page, and the setting up of the app's own
// connection to the server (phone.js).
//
//   page -> app   {type: "hello"}       the page has loaded, or a message
//                                       box has just been drawn
//   app -> page   {type: "share", id, text, files: [{url, name, type, size}]}
//                                       sent after a hello while a share
//                                       waits, and when one arrives
//   page -> app   {type: "taken", id}   the page has the share's contents
//   page -> app   {type: "watch-release"}
//                                       the page lost a touch that is still
//                                       going on (a hold on the microphone)
//   app -> page   {type: "released"}    that touch has ended, or none was
//                                       going on
//   page -> app   {type: "viewers", open}
//                                       whether anything Back closes is open
//                                       over the page (a viewer, a header
//                                       overlay, the menu, the topic list:
//                                       viewers.js), sent when that changes
//   app -> page   {type: "back"}        Back was pressed while one was: the
//                                       page closes the topmost
//   page -> app   {type: "back-unhandled"}
//                                       none was open by then, so the app
//                                       does what Back does otherwise
//
// The connection the app keeps to the server in the background, which
// the settings page sets up (see phone.js for what each means):
//
//   page -> app   {type: "connection-state"}
//   app -> page   {type: "connection", enrolled, device, state, notifications}
//   page -> app   {type: "connect"}
//   app -> page   {type: "app-key", public_key, app}
//                 or {type: "connection-failed"}
//   page -> app   {type: "enrolled", public_key}
//   page -> app   {type: "disconnect"}
//   app -> page   {type: "disconnected"}
//   page -> app   {type: "notifications-ask"}
//   page -> app   {type: "location-on"} or {type: "location-off"}
//
// Push-to-talk (ptt.js), for buttons the page cannot hear itself:
//
//   page -> app   {type: "ptt-key", key}
//                                       the key the app is to catch, by its
//                                       name in ptt.js ("VolumeDown",
//                                       "VolumeUp", "HeadsetHook"), or null
//                                       for none; sent when a message box
//                                       comes or goes and when the choice
//                                       changes
//   app -> page   {type: "ptt", down, source, key}
//                                       a push-to-talk button went down
//                                       (true) or came up (false); source
//                                       is "key" for a key the app caught,
//                                       "flic" for a Flic button; key, on a
//                                       press of a key the app caught,
//                                       names it (from 0.3.1)
//
// The phone's assistant gesture has messages of its own, listed in
// assist.js, and so does reading replies aloud, in read_aloud.js and
// server_voice.js. stir.js has the one that keeps the page from being
// frozen meanwhile.
//
// A file's url is an address on this server that the app answers itself,
// so the bytes come straight from the phone and are then uploaded like
// any other attachment.

import {viewers} from "./viewers.js"

// Marks the app in the browser's name for itself. JosephWeb.Auth.device_name/1
// looks for the same words.
const APP = /\bJosephAndroid\//

// Whether this page is shown by the Android app.
export const inApp = (agent = navigator.userAgent) => APP.test(agent)

// Whether it is shown by the app of `version` ([0, 3, 0]) or a later one,
// by the version the app adds to the browser's name for itself
// (android/app/build.gradle.kts has its versionName).
export function appSince(version, agent = navigator.userAgent) {
  const found = /\bJosephAndroid\/(\d+)\.(\d+)\.(\d+)\b/.exec(agent)
  if (!found) return false
  const own = found.slice(1).map(Number)
  for (let i = 0; i < own.length; i++) {
    if (own[i] !== version[i]) return own[i] > version[i]
  }
  return true
}

// What to do with a share on this page. With a message box here, its
// files go to that box. On any other page that needs a login (settings,
// schedules) the app goes to the conversation, whose box takes them. The
// conversation while it is still being drawn, and the login page, wait:
// the box says hello when it is there.
export const shareStep = ({forms, path}) => {
  if (forms > 0) return "take"
  if (path === "/" || path === "/login" || path.startsWith("/login/")) return "wait"
  return "home"
}

// Shared text joins what is already in the box, after it.
export const withText = (current, text) => {
  const shared = (text || "").trim()
  if (shared === "") return current
  const before = current.replace(/\s+$/, "")
  return before === "" ? shared : `${before}\n\n${shared}`
}

// Who waits to hear that a lost touch has ended (watchRelease).
let onRelease = null

// Who hears the app's other messages, by type (onApp).
const listeners = new Map()

// The attach forms on the page (the Attach hook, in attachments.js).
let forms = []
// The id of the share being taken, so that a second offer of it is ignored.
let taking = null

const bridge = () => (typeof window === "undefined" ? null : window.JosephAndroid)

const say = message => {
  const app = bridge()
  if (app) app.postMessage(JSON.stringify(message))
}

async function fetched(file) {
  try {
    const response = await fetch(file.url, {cache: "no-store"})
    if (!response.ok) return null
    return new File([await response.blob()], file.name, {type: file.type})
  } catch (_error) {
    // The app tells the user which file it could not read.
    return null
  }
}

async function take(share) {
  const step = shareStep({forms: forms.length, path: window.location.pathname})
  if (step === "home") return window.location.assign("/")
  if (step !== "take" || taking === share.id) return

  taking = share.id
  try {
    const form = forms[0]
    const files = (await Promise.all((share.files || []).map(fetched))).filter(Boolean)
    // The form may have gone while the files were read. The share then
    // stays with the app for the next page.
    if (!forms.includes(form)) return

    if (files.length > 0) form.upload(form.el.dataset.upload, files)

    const box = document.getElementById(form.el.dataset.box)
    if (box && share.text) {
      box.value = withText(box.value, share.text)
      // The message box's own hook hears this and grows the box.
      box.dispatchEvent(new Event("input", {bubbles: true}))
    }
    say({type: "taken", id: share.id})
  } finally {
    taking = null
  }
}

// Called once for each page load.
export function watchAndroid() {
  const app = bridge()
  if (!app) return
  app.onmessage = event => {
    let message
    try {
      message = JSON.parse(event.data)
    } catch (_error) {
      return
    }
    if (message && message.type === "share") take(message)
    if (message && message.type === "released") released()
    if (message && message.type === "back" && !viewers.closeTop()) say({type: "back-unhandled"})
    if (message && listeners.has(message.type)) {
      for (const callback of [...listeners.get(message.type)]) callback(message)
    }
  }
  say({type: "hello"})
  viewers.listen(open => say({type: "viewers", open}))
}

// Whether there is an app to speak to.
export const hasApp = () => bridge() != null

// Says something to the app. Nothing happens in a browser.
export const tellApp = message => say(message)

// Has `callback` called with each message of `type` the app sends.
// Answers a function that stops it.
export function onApp(type, callback) {
  if (!listeners.has(type)) listeners.set(type, new Set())
  listeners.get(type).add(callback)
  return () => listeners.get(type)?.delete(callback)
}

function released() {
  const callback = onRelease
  onRelease = null
  if (callback) callback()
}

// The browser cancelled a touch while the finger may still be down, and
// tells the page nothing more of it. The app sees the finger itself, and
// says when it leaves the screen: `callback` is called then. Answers
// whether the app will, which it never does in a browser. A second watch
// replaces the first.
export function watchRelease(callback) {
  if (!bridge()) return false
  onRelease = callback
  say({type: "watch-release"})
  return true
}

// Nobody waits for the release any more.
export function unwatchRelease(callback) {
  if (onRelease === callback) onRelease = null
}

// An attach form was drawn: it can take a share that was waiting for one.
export function attachMounted(hook) {
  forms.push(hook)
  say({type: "hello"})
}

export function attachDestroyed(hook) {
  forms = forms.filter(form => form !== hook)
}
