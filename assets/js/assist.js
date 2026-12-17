// Joseph as the phone's digital assistant (issue #52). Holding the power
// button, or whatever gesture Android gives the assistant, opens the
// Android app, which tells the page {type: "assist"}. The conversation's
// message box then starts a dictation by itself, which a pause ends
// (pause.js) or a tap on the panel, since Android tells an app nothing of
// the button being let go. Its words go into the box as any dictation's
// do, and if the box was empty they are sent:
//
//   * With the phone unlocked, after a short countdown above the box,
//     which "Don't send", a touch on the box or a key stops, leaving the
//     words there to edit.
//   * Over the lock screen, the app covers the conversation with a screen
//     of its own, and sending waits for the phone to be unlocked: the
//     app asks Android to show the unlock, and once the user has unlocked
//     the words go at once. If they do not unlock, the words stay in the
//     box and the app's screen offers to unlock or to throw them away.
//
// A draft already in the box is never sent this way: the words are added
// to it and the user sends it themselves.
//
// The messages with the app (android.js lists the others):
//
//   app -> page   {type: "assist"}      the assistant gesture: start a
//                                       dictation in the conversation; sent
//                                       again after each hello until taken
//   page -> app   {type: "assist-taken"}
//                                       the page has started it
//   page -> app   {type: "assist-state", state, text}
//                                       how the dictation stands, for the
//                                       app's screen over the lock screen:
//                                       "listening", "transcribing",
//                                       "sending", "kept" (the words are
//                                       in the box, unsent), "draft" (added
//                                       to a draft), "nothing" (nothing was
//                                       heard), "error" (text says what),
//                                       "sent" or "idle"
//   app -> page   {type: "assist-stop"} the app's screen was tapped: stop
//                                       listening
//   app -> page   {type: "assist-discard"}
//                                       throw the kept words away
//   page -> app   {type: "unlock"}      the words are ready to send
//   app -> page   {type: "unlocked", was}
//                                       the phone is unlocked: "open" if
//                                       it already was, "locked" if the
//                                       user has just unlocked it
//   app -> page   {type: "unlock-failed"}
//                                       the user did not unlock
//
// And for the settings (AssistantSetting):
//
//   page -> app   {type: "assistant-state"}
//   app -> page   {type: "assistant", held}
//                                       whether Joseph is the phone's
//                                       digital assistant now
//   page -> app   {type: "assistant-settings"}
//                                       open Android's settings, where the
//                                       user chooses the assistant (an app
//                                       cannot choose itself)
//
// The pure parts (assistStep, afterText) are tested in node, in
// assets/test/assist.test.mjs, and the countdown in a browser, in
// assets/test/read_aloud_dom.test.mjs.

import {appAtLeast, hasApp, onApp, tellApp} from "./android.js"

// The first version of the Android app that can be the assistant.
export const APP_ASSIST_SINCE = [0, 4, 0]

// How long the countdown before sending lasts, in seconds.
export const SEND_AFTER = 3

// What to do with the gesture on this page. A message box for Joseph's
// conversation starts the dictation. The conversation while it is still
// being drawn, and the login page, wait for it. Any other page goes to
// the conversation.
export function assistStep({joseph, path}) {
  if (joseph) return "start"
  if (path === "/" || path === "/login" || path.startsWith("/login/")) return "wait"
  return "home"
}

// What follows the dictation's final text: it is sent if it was all the
// box held, added to a draft otherwise, and with no words nothing is.
export function afterText({text, wasEmpty}) {
  if (!text || !text.trim()) return "nothing"
  return wasEmpty ? "send" : "draft"
}

// The Dictation hooks of message boxes for Joseph's conversation.
const hooks = new Set()
let pending = false
let installed = false

function install() {
  if (installed) return
  installed = true
  onApp("assist", () => {
    pending = true
    take()
  })
  onApp("assist-stop", () => {
    for (const hook of hooks) if (hook.assisting && hook.state === "listening") hook.stop("app-stop")
  })
  onApp("assist-discard", () => {
    for (const hook of hooks) discard(hook)
  })
  onApp("unlocked", ({was}) => {
    for (const hook of hooks) unlocked(hook, was)
  })
  onApp("unlock-failed", () => {
    for (const hook of hooks) {
      if (hook.waiting !== "unlock") continue
      hook.waiting = "unlock-again"
      report(hook, "kept")
      hook.hint("Unlock the phone to send this")
    }
  })
}

// The gesture can come before any message box is drawn (the app sends it
// after the page's first hello), so the page listens from the start.
install()

function take() {
  if (!pending) return
  const hook = [...hooks][0]
  const step = assistStep({joseph: Boolean(hook), path: window.location.pathname})
  if (step === "home") return window.location.assign("/")
  if (step !== "start") return
  pending = false
  tellApp({type: "assist-taken"})
  hook.assist()
}

// A message box for Joseph's conversation was drawn. A gesture that came
// before it starts now.
export function assistMounted(hook) {
  install()
  hooks.add(hook)
  take()
}

export function assistDestroyed(hook) {
  hooks.delete(hook)
  stopCountdown(hook)
}

// Tells the app how the dictation stands, for its screen over the lock
// screen. Nothing happens in a browser.
export function report(_hook, state, text) {
  tellApp(text === undefined ? {type: "assist-state", state} : {type: "assist-state", state, text})
}

// The dictation the gesture started has its final text, which the hook
// has put in the box.
export function assistFinished(hook, {text, wasEmpty}) {
  const next = afterText({text, wasEmpty})
  if (next === "nothing") return report(hook, "nothing")
  // What else the box holds is not shown over the lock screen.
  if (next === "draft") return report(hook, "draft")
  report(hook, "sending", text)
  hook.waiting = "unlock"
  // In a browser there is no lock screen to ask about.
  if (hasApp()) tellApp({type: "unlock"})
  else unlocked(hook, "open")
}

function unlocked(hook, was) {
  if (hook.waiting !== "unlock" && hook.waiting !== "unlock-again") return
  hook.waiting = null
  // The user has just unlocked to send, which is all the confirmation
  // needed. With the phone open, there is a moment to stop it.
  if (was === "locked") send(hook)
  else countdown(hook)
}

function send(hook) {
  stopCountdown(hook)
  const box = hook.box()
  if (!box || !box.form || box.value.trim() === "") return report(hook, "idle")
  box.form.requestSubmit()
  report(hook, "sent")
}

function discard(hook) {
  if (!hook.waiting) return
  hook.waiting = null
  stopCountdown(hook)
  const box = hook.box()
  if (box) hook.write(box, "", 0)
  report(hook, "idle")
}

// The countdown above the box, which sends when it reaches nought.
function countdown(hook) {
  const panel = document.getElementById(hook.el.dataset.assist || "")
  if (!panel) return send(hook)
  stopCountdown(hook)
  const box = hook.box()
  const text = panel.querySelector("[data-assist-text]")
  let left = SEND_AFTER
  const show = () => (text.textContent = `Sending in ${left}…`)
  show()
  panel.hidden = false
  hook.say(`Sending in ${left} seconds`)

  // Anything the user does to the box or the panel stops it, and the
  // words stay to be edited and sent by hand.
  const cancel = event => {
    if (event && event.type === "keydown" && ["Shift", "Control", "Alt", "Meta"].includes(event.key)) return
    if (event && event.target && event.target.closest && event.target.closest("[data-assist-send]")) return
    stopCountdown(hook)
    report(hook, "kept")
    hook.say("Not sent")
  }
  const now = event => {
    event.preventDefault()
    send(hook)
  }
  const sendButton = panel.querySelector("[data-assist-send]")
  const cancelButton = panel.querySelector("[data-assist-cancel]")
  // The user's own typing comes as input events that the hook did not
  // write itself (corrections arriving during the countdown are its own).
  const typed = () => {
    if (!hook.ours) cancel()
  }
  const listeners = [
    [cancelButton, "click", cancel],
    [sendButton, "click", now],
    [box, "pointerdown", cancel],
    [box, "input", typed],
    [document, "keydown", cancel],
  ].filter(([target]) => target)
  listeners.forEach(([target, type, fn]) => target.addEventListener(type, fn))
  const timer = window.setInterval(() => {
    left -= 1
    if (left > 0) return show()
    send(hook)
  }, 1000)
  hook.countdown = {panel, timer, listeners}
}

function stopCountdown(hook) {
  const running = hook.countdown
  if (!running) return
  hook.countdown = null
  window.clearInterval(running.timer)
  running.listeners.forEach(([target, type, fn]) => target.removeEventListener(type, fn))
  running.panel.hidden = true
}

// The settings' section (#settings-assistant), shown in the Android app
// alone: whether Joseph is the phone's assistant, and a button to
// Android's settings, where the user chooses. It asks again when the user
// comes back from them.
export const AssistantSetting = {
  mounted() {
    if (!hasApp() || !appAtLeast(APP_ASSIST_SINCE)) return
    this.el.hidden = false
    this.state = this.el.querySelector("[data-assistant-state]")
    this.button = this.el.querySelector("[data-assistant-open]")
    this.button.addEventListener("click", () => tellApp({type: "assistant-settings"}))
    this.unlisten = onApp("assistant", ({held}) => {
      this.state.textContent = held
        ? "Joseph is this phone's assistant."
        : "Joseph is not this phone's assistant. In Android's settings, choose Joseph as the digital assistant app."
    })
    this.ask = () => {
      if (document.visibilityState === "visible") tellApp({type: "assistant-state"})
    }
    document.addEventListener("visibilitychange", this.ask)
    this.ask()
  },

  destroyed() {
    if (this.unlisten) this.unlisten()
    if (this.ask) document.removeEventListener("visibilitychange", this.ask)
  },
}
