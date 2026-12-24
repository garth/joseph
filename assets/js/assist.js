// Joseph as the phone's digital assistant (issue #52). Holding the power
// button, or whatever gesture Android gives the assistant, opens the
// Android app, which tells the page {type: "assist"}. The conversation's
// message box then starts a dictation by itself, which a pause ends
// (pause.js) or a tap on the panel, since Android tells an app nothing of
// the button being let go. Its words go into the box as any dictation's
// do, and if the box was empty they are sent:
//
//   * With the phone unlocked, after a short countdown above the box,
//     which shows the words and which "Don't send", a touch on the box or
//     a key stops, leaving the words there to edit. So does anything that
//     means the user is no longer watching it or has moved on: the page
//     going out of sight (the phone locking), the phone's screen going
//     off, or another dictation starting. At nought it sends only from a
//     page in sight, with no dictation running and no files waiting to go
//     with the words.
//   * Over the lock screen, the app covers the conversation with a screen
//     of its own, and sending waits for the phone to be unlocked: the
//     app asks Android to show the unlock, and once the user has unlocked
//     the same countdown runs. Android's prompt covers the app's screen
//     and takes every touch, so an unlock alone is no sign that the user
//     wants the words sent, and until then they had no way to say no. If
//     they do not unlock, or the screen goes off, the words stay in the
//     box and the app's screen offers to unlock or to throw them away. A
//     later unlock for some other reason sends nothing: the app says
//     "unlocked" only of an unlock asked for these words and not given up
//     since (Unlocks in the Android app).
//
// Over the lock screen the app shows the words as they are heard, from the
// live text, and then the final ones. It is only ever told the words of
// the gesture's own dictation, never what else the box holds.
//
// Words a gesture leaves in the box unsent are not a draft of the user's.
// The next gesture clears them, so that it is sent like any other, unless
// the user has changed the box since (leftWords).
//
// Nor are words that may not be the user's: Whisper makes words up from
// noise ("Thank you.", "I have a question."), so words heard with little
// clear speech (pause.js's heard().faint), or that are only one of the
// phrases it is known to make up (madeUp), stay in the box unsent, with a
// hint to check them. Over the lock screen the app shows them and offers
// to unlock and send them, or to throw them away.
//
// A draft already in the box is never sent this way: the words are added
// to it and the user sends it themselves. The box counts as a draft if it
// held anything when the dictation started or holds more than its words
// when it ends (something shared into the box meanwhile), and so do files
// waiting to be sent with the message.
//
// A gesture the page cannot take at once (the conversation still being
// drawn) waits for as long as the app does (ASSIST_WAIT_MS), then is
// dropped. On the login page the app is told, so its screen can say so.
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
//                                       "listening" and "transcribing"
//                                       (each with the words heard so far
//                                       as text, once there are any),
//                                       "sending", "kept" (the words are
//                                       in the box, unsent, with the text
//                                       if the app has not had it), "draft"
//                                       (added to a draft), "nothing"
//                                       (nothing was heard), "error" (text
//                                       says what),
//                                       "long" (the dictation ran to its
//                                       longest and its words were kept),
//                                       "unsure" (the words, in text, may
//                                       not be the user's and were kept),
//                                       "login" (the page wants a login
//                                       first), "sent" or "idle"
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
//   app -> page   {type: "screen-off"}  the phone's screen went off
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

import {appSince, hasApp, onApp, tellApp} from "./android.js"
import {PAUSE} from "./pause.js"

// The first version of the Android app that can be the assistant.
export const APP_ASSIST_SINCE = [0, 4, 1]

// How long the countdown before sending lasts, in seconds.
export const SEND_AFTER = 3

// How long a gesture waits for the page to take it, in milliseconds. The
// app waits as long (Assist.WAIT_MS in the Android app).
export const ASSIST_WAIT_MS = 15_000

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
// box held, from start to end, with no files waiting, added to a draft
// otherwise, and with no words nothing is. `box` is what the box holds
// now, with the words in it; left out, only `wasEmpty` counts. Words of a
// dictation that ran to its longest (pause.js) are kept ("long"), and so
// are words heard faintly or made up ("unsure").
export function afterText({text, wasEmpty, box, attached = false, limited = false, faint = false}) {
  if (!text || !text.trim()) return "nothing"
  if (limited) return "long"
  if (!wasEmpty || attached) return "draft"
  if (box !== undefined && box.trim() !== text.trim()) return "draft"
  if (faint || madeUp(text)) return "unsure"
  return "send"
}

// What Whisper writes from silence or noise, learnt from the subtitles it
// was trained on, as the words are once case, punctuation and spaces are
// gone. Only the whole of a dictation counts: "Thank you, that's all" is
// the user's.
const MADE_UP = new Set([
  "",
  "you",
  "thank you",
  "thank you very much",
  "thank you so much",
  "thanks",
  "thanks for watching",
  "thank you for watching",
  "thanks for listening",
  "thank you for listening",
  "please subscribe",
  "subscribe",
  "like and subscribe",
  "bye",
  "bye bye",
  "goodbye",
  "okay",
  "ok",
  "oh",
  "so",
  "hmm",
  "um",
  "uh",
  "i have a question",
  "im sorry",
  "subtitles by the amaraorg community",
  "music",
  "applause",
  "silence",
])

export function madeUp(text) {
  const words = String(text)
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\s]/gu, "")
    .replace(/\s+/g, " ")
    .trim()
  return MADE_UP.has(words)
}

// Whether files are waiting to be sent with the box's message: the form
// says so (JosephWeb's composer sets data-has-attachments).
function attached(box) {
  return Boolean(box && box.form && box.form.hasAttribute("data-has-attachments"))
}

// The Dictation hooks of message boxes for Joseph's conversation.
const hooks = new Set()
// When the gesture waiting to be taken came, or null.
let pending = null
let installed = false

function install() {
  if (installed) return
  installed = true
  onApp("assist", () => {
    pending = Date.now()
    take()
  })
  onApp("assist-stop", () => {
    for (const hook of hooks) if (hook.assisting && hook.state === "listening") hook.stop("app-stop")
  })
  onApp("assist-discard", () => {
    for (const hook of hooks) discard(hook)
  })
  onApp("unlocked", () => {
    for (const hook of hooks) unlocked(hook)
  })
  onApp("screen-off", () => {
    for (const hook of hooks) {
      // Its words are not ready yet. The phone may be unlocked for some
      // other reason by the time they are.
      if (hook.assisting) hook.screenWentOff = true
      if (hook.countdown) keep(hook)
      else notUnlocked(hook)
    }
  })
  onApp("unlock-failed", () => {
    for (const hook of hooks) notUnlocked(hook)
  })
}

// The user backed out of the unlock, or the screen went off before it was
// given: the words stay in the box until the user asks for them to go. The
// app has `text` already, unless the screen went off before it was ready.
function notUnlocked(hook, text) {
  if (hook.waiting !== "unlock") return
  hook.waiting = "unlock-again"
  report(hook, "kept", text)
  hook.hint("Unlock the phone to send this")
}

// The gesture can come before any message box is drawn (the app sends it
// after the page's first hello), so the page listens from the start.
install()

function take() {
  if (pending === null) return
  if (Date.now() - pending > ASSIST_WAIT_MS) {
    pending = null
    return
  }
  const hook = [...hooks][0]
  const path = window.location.pathname
  const step = assistStep({joseph: Boolean(hook), path})
  if (step === "home") return window.location.assign("/")
  if (step !== "start") {
    if (path !== "/") report(null, "login")
    return
  }
  pending = null
  tellApp({type: "assist-taken"})
  // Whatever an earlier gesture left waiting (an unlock not given, a
  // countdown) is over: this one's words decide what is sent.
  for (const each of hooks) {
    each.waiting = null
    each.screenWentOff = false
    stopCountdown(each)
  }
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

// Whether a gesture's dictation is going on or its words are about to be
// sent. A reload of the page would lose them (stale_page.js).
export function assistBusy() {
  return [...hooks].some(hook => Boolean(hook.assisting || hook.countdown || hook.waiting === "unlock"))
}

// Where the words a gesture left in the box are kept, so that they are
// still known as such after a reload, which brings the box's text back.
const LEFT = "joseph:assist-left"

// A gesture's words are all the box holds, and they may stay there unsent.
function leave(hook, words) {
  hook.left = words
  try {
    window.localStorage.setItem(LEFT, words)
  } catch (_error) {}
}

// The user has typed in the box, or its message has gone: what it holds
// from now on is theirs.
export function boxTouched(hook) {
  if (!hooks.has(hook)) return
  hook.left = null
  try {
    window.localStorage.removeItem(LEFT)
  } catch (_error) {}
}

// The hook has changed the words itself: a correction that came after the
// final text.
export function boxCorrected(hook, before, after) {
  if (leftWords(hook) === before) leave(hook, after)
}

function leftWords(hook) {
  if (typeof hook.left === "string") return hook.left
  try {
    return window.localStorage.getItem(LEFT)
  } catch (_error) {
    return null
  }
}

// Whether all the box holds is words an earlier gesture left there, which
// the user has not touched: the next gesture's dictation clears them. With
// files waiting to go with them they are a message the user is writing.
export function leftFromGesture(hook) {
  const box = hook.box()
  const words = leftWords(hook)
  return Boolean(box && words && box.value === words && !attached(box))
}

// Tells the app how the dictation stands, for its screen over the lock
// screen. Nothing happens in a browser.
export function report(_hook, state, text) {
  tellApp(text === undefined ? {type: "assist-state", state} : {type: "assist-state", state, text})
}

// The dictation the gesture started has its final text, which the hook
// has put in the box.
export function assistFinished(hook, {text, wasEmpty, limited = false, faint = false}) {
  const box = hook.box()
  const next = afterText({text, wasEmpty, box: box ? box.value : undefined, attached: attached(box), limited, faint})
  hook.waiting = null
  if (next === "long" || next === "unsure" || next === "send") {
    if (wasEmpty && box && box.value.trim() === text.trim()) leave(hook, box.value)
  }
  if (next === "nothing") return report(hook, "nothing")
  if (next === "long") {
    report(hook, "long")
    return hook.hint(`Stopped after ${PAUSE.longestMs / 1000} seconds, and not sent`)
  }
  // What else the box holds is not shown over the lock screen.
  if (next === "draft") return report(hook, "draft")
  if (next === "unsure") {
    // Kept as words the user did not unlock for are: the app's screen
    // shows them and its unlock sends them, and a discard clears them.
    hook.waiting = "unlock-again"
    report(hook, "unsure", text)
    return hook.hint("Not sent: check that these are your words")
  }
  hook.waiting = "unlock"
  if (hook.screenWentOff) return notUnlocked(hook, text)
  report(hook, "sending", text)
  // In a browser there is no lock screen to ask about.
  if (hasApp()) tellApp({type: "unlock"})
  else unlocked(hook)
}

// The phone is open for these words, whether the user has just unlocked it
// or it already was. Either way there is a moment to stop them.
function unlocked(hook) {
  if (hook.waiting !== "unlock" && hook.waiting !== "unlock-again") return
  hook.waiting = null
  countdown(hook)
}

function send(hook) {
  stopCountdown(hook)
  const box = hook.box()
  if (!box || !box.form || box.value.trim() === "") return report(hook, "idle")
  // Files attached meanwhile would go with the words unseen, and the user
  // is not watching a page out of sight or one taking a new dictation.
  if (attached(box) || document.visibilityState !== "visible" || hook.state !== "idle") return keep(hook)
  box.form.requestSubmit()
  report(hook, "sent")
}

// The countdown is stopped and the words stay in the box, unsent.
function keep(hook) {
  stopCountdown(hook)
  report(hook, "kept")
  hook.say("Not sent")
}

function discard(hook) {
  if (!hook.waiting) return
  hook.waiting = null
  stopCountdown(hook)
  const box = hook.box()
  if (box) hook.write(box, "", 0)
  report(hook, "idle")
}

// The countdown above the box, which shows the words that will go, all of
// them, and sends when it reaches nought.
function countdown(hook) {
  const panel = document.getElementById(hook.el.dataset.assist || "")
  if (!panel) return send(hook)
  stopCountdown(hook)
  const box = hook.box()
  const text = panel.querySelector("[data-assist-text]")
  let left = SEND_AFTER
  const show = () => (text.textContent = `Sending in ${left}…`)
  const words = panel.querySelector("[data-assist-words]")
  const showWords = () => words && (words.textContent = box ? box.value.trim() : "")
  show()
  showWords()
  panel.hidden = false
  hook.say(`Sending in ${left} seconds`)

  // Anything the user does to the box or the panel stops it, and the
  // words stay to be edited and sent by hand.
  const cancel = event => {
    if (event && event.type === "keydown" && ["Shift", "Control", "Alt", "Meta"].includes(event.key)) return
    if (event && event.target && event.target.closest && event.target.closest("[data-assist-send]")) return
    keep(hook)
  }
  const hidden = () => {
    if (document.visibilityState !== "visible") keep(hook)
  }
  // Push-to-talk or the microphone button starting a dictation.
  const dictating = event => {
    if (event.detail && event.detail.state === "starting") keep(hook)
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
    if (hook.ours) showWords()
    else cancel()
  }
  const listeners = [
    [cancelButton, "click", cancel],
    [sendButton, "click", now],
    [box, "pointerdown", cancel],
    [box, "input", typed],
    [document, "keydown", cancel],
    [document, "visibilitychange", hidden],
    [window, "joseph:dictation", dictating],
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
    if (!hasApp() || !appSince(APP_ASSIST_SINCE)) return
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
