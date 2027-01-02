// The microphone button in the message box (JosephWeb.ComposerComponents).
// The audio goes to the server over the "dictation:<id>" channel as 16 kHz
// PCM frames, and the text comes back and goes into the box. The audio is
// kept only in this page's memory and the server's, and only until the
// text arrives.
//
// A tap starts dictation and a second tap stops it. Holding the button
// for longer than HOLD_MS is push-to-talk: letting go stops it. A press
// the browser cancels is not a letting go (assets/js/press.js). On Android,
// Chromium cancels the touches of a window that loses focus, even for a
// moment with the finger still down, and then tells the page nothing more
// of that touch, not even its end. An accessibility service that reads the
// clipboard does that by taking the focus with a window of one pixel. The
// Android app holds such a loss back until the finger lifts, and if a touch
// is cancelled all the same it says when the finger leaves the screen
// (watchRelease in assets/js/android.js). In Chrome nothing tells the page,
// and the panel says to tap to stop.
// Escape, or a tap while it transcribes, throws the dictation away.
//
// A key held down does the same as holding the button, and so does a
// button the Android app hears (assets/js/ptt.js, which calls holdDown and
// holdUp here).
//
// The phone's assistant gesture starts one in the conversation's box
// (assets/js/assist.js, which calls assist here). Nothing says when that
// gesture ends, so a pause ends such a dictation (assets/js/pause.js), as
// does a tap, and its words are then sent if the box held nothing else.
//
// On a touch screen a panel over the box says which of the two it is
// ("Tap to stop", "Release to stop"), with the time and the level, and is
// a stop button itself while a tap would stop (assets/js/dictation_panel.js).
// Until the user has held the button once, it also says that holding
// works. The phone buzzes briefly when the microphone opens and when it
// stops, and a long press on the button selects nothing and opens no menu.
//
// The text Whisper heard goes in first. When the server's correction pass
// changes words, the corrected text takes its place and a strip of chips
// above the box shows each change ("dominoes → Domino's"); a chip puts the
// words back, and the server is told, so that it does not make that change
// again. Words the user retypes in dictated text are told to the server as
// what was misheard ("Blue Queen" → Glühwein), which it learns when they
// are a term it knows.
//
// While the user speaks, the server may send live text (`interim`), which
// a row above the box shows in faint ink until the final text takes its
// place (assets/js/live_text.js). It never goes into the box, so it cannot
// be sent or kept as a draft.
//
// Every wait has an end: the token, the worklet's last frame and the
// text each have a timeout. The microphone is let go as soon as anything
// ends the dictation.
//
// A connection that drops, or does not come, ends the server's half of a
// dictation, and the audio it held. The page still has the whole
// recording, so it joins its channel again and sends it again (connect,
// lost). While it waits the recording goes on, the page says that there is
// no connection, and once the recording has stopped it offers "Try again"
// and "Discard". A recording is at most as long as the server allows
// (data-max-seconds), by the audio that came and by the clock, and waits
// KEEP_MS for its connection at the most; then it is dropped, and the page
// says so. It is never anywhere but in this page's memory.
//
// What belongs to one dictation's connection is kept on `this.attempt`:
// its ID, when it began, its ask for a token, since when and how often
// the connection has failed, and whether the page says so. A cancel or a
// failure lets go of the attempt, and all of that with it.
//
// The screen is kept on while a dictation listens or waits for its text,
// whatever the setting says (assets/js/wake_lock.js). Every way of starting
// one and of ending one goes through setState, which takes that reason and
// gives it back.

import {userSocket} from "./user_socket.js"
import {frame, insertText, clock, RATE} from "./pcm.js"
import {WORKLET} from "./capture_worklet.js"
import {inApp, watchRelease, unwatchRelease} from "./android.js"
import {follow, intact, replace, undo, retyped} from "./segment.js"
import {panelText} from "./dictation_panel.js"
import {pressEnd} from "./press.js"
import {requestToken} from "./token_request.js"
import {accept, render as renderLive, clear as clearLive} from "./live_text.js"
import {createHold} from "./mic_hold.js"
import {holdEdge, holdMounted, holdDestroyed} from "./ptt.js"
import {pauseWatch} from "./pause.js"
import {
  assistMounted,
  assistDestroyed,
  assistFinished,
  boxCorrected,
  boxTouched,
  leftFromGesture,
  report,
  QUICK_WAIT_MS,
} from "./assist.js"
import {screenReason, DICTATION} from "./wake_lock.js"
import {showToast} from "./toast.js"

const HOLD_MS = 300
const TOKEN_MS = 5000
// How long the page waits before it tries a lost connection again: the
// first time soon, since most drops are short, and then less often.
const RETRY_MS = [1000, 2000, 4000, 8000]
// How long a recording that has stopped is kept for a connection that
// does not come back, and the longest recording when the server has not
// said (data-max-seconds).
const KEEP_MS = 5 * 60_000
const MAX_SECONDS = 120
// How far past the longest recording the clock may run before it ends one
// whose audio has stopped coming.
const CLOCK_SLACK_MS = 2000
// Recording goes on this long after a stop, so the last word is not cut.
const TAIL_MS = 250
const FLUSH_MS = 500
// How long the audio may take to start before the page says so.
const AUDIO_START_MS = 1500
// What the page says when the correction pass fell back.
export const fallbackHint = fallback =>
  ({
    queue: "Corrections skipped: the GPU was busy",
    model: "Corrections limited: the local model gave no answer",
    dropped: "Corrections skipped: too many words would change",
  })[fallback] || null

// How long the raw text waits for its corrections.
const CORRECTIONS_MS = 20000
// How many of the latest events a stop reports.
const TRACE_MAX = 24
// The verdicts the server may give on the end of speech (Joseph.Dictation.Turn).
const TURN_VERDICTS = ["finished", "unsure", "unfinished"]

let workletUrl = null
const worklet = () =>
  (workletUrl ||= URL.createObjectURL(new Blob([WORKLET], {type: "application/javascript"})))

const newId = () =>
  window.crypto && crypto.randomUUID
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`

const touch = () => window.matchMedia && window.matchMedia("(pointer: coarse)").matches

// Whether this browser has seen the user dictate by holding the button.
const HELD_KEY = "joseph:dictation-held"
const heldBefore = () => {
  try {
    return window.localStorage.getItem(HELD_KEY) === "1"
  } catch (_error) {
    return false
  }
}
const rememberHeld = () => {
  try {
    window.localStorage.setItem(HELD_KEY, "1")
  } catch (_error) {}
}

// A short buzz on a phone; browsers without it (iOS) do nothing.
const buzz = pattern => {
  if (touch() && navigator.vibrate) {
    try {
      navigator.vibrate(pattern)
    } catch (_error) {}
  }
}

const MESSAGES = {
  busy: "Another dictation is open on this device.",
  replaced: "A newer dictation on this device took over from this one.",
  unauthorised: "This device is no longer logged in. Reload the page.",
  not_enabled: "Dictation is not set up on this server.",
  engine_down: "The speech engine is not running. Try again in a moment.",
  engine_failed: "The speech engine failed on this dictation. Try again.",
  timeout: "The speech engine took too long. Try again.",
  garbled: "The speech engine gave garbled text, so none was inserted. Try again.",
  too_long: "That was longer than a dictation may be.",
  too_fast: "The audio came faster than speech can.",
  frames_missing: "Some of the audio was lost on the way. Try again.",
  bad_frame: "The audio could not be read.",
  no_microphone: "No microphone was found.",
  insecure: "The microphone needs the page to be served over HTTPS.",
  connection: "The connection to the server was lost. Try again.",
  gone: `The connection did not come back in ${KEEP_MS / 60_000} minutes, so the recording was discarded.`,
  audio_suspended: "The browser did not start the audio. Tap the microphone again.",
}

function deniedMessage() {
  if (inApp()) return "Joseph may not use the microphone. Allow it in the phone's settings, under Apps, Joseph, Permissions."
  if (/iPhone|iPad/.test(navigator.userAgent))
    return "The microphone was not allowed. Allow it when asked. An app on the Home Screen is asked once each time it opens."
  return "The microphone was not allowed. Allow it for this site in the browser's site settings."
}

function stopTracks(stream) {
  if (stream) stream.getTracks().forEach(track => track.stop())
}

// The stream of the last dictation, kept switched off for a few minutes so
// that the next one does not make iOS ask for the microphone again (see
// assets/js/mic_hold.js). The Android app does not keep it. One for the page, whichever composer used it.
const hold = createHold(inApp() ? {ms: 0} : {})
// Hidden pages let it go at once: a phone shows its microphone indicator
// for a live stream, and an iPhone mutes it in the background anyway.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") hold.drop()
})
window.addEventListener("pagehide", () => hold.drop())
const watched = new WeakSet()

// Whether a dictation in any box records, waits for its text or waits for
// its corrections. A reload of the page would lose it (stale_page.js);
// the text itself is safe once it is in the box, which keeps its draft.
const hooks = new Set()
export function dictationBusy() {
  return [...hooks].some(
    hook => ["starting", "listening", "transcribing"].includes(hook.state) || Boolean(hook.correcting)
  )
}

export const Dictation = {
  mounted() {
    hooks.add(this)
    this.button = this.el.querySelector("[data-dictation-button]")
    this.status = this.el.querySelector("[data-dictation-status]")
    this.time = this.el.querySelector("[data-dictation-time]")
    this.message = document.getElementById(this.el.dataset.message)
    this.panel = document.getElementById(this.el.dataset.panel)
    this.mode = "tap"
    this.state = "idle"
    this.attempt = null
    this.timers = {}
    this.strip = document.getElementById(this.el.dataset.corrections)
    this.live = document.getElementById(this.el.dataset.live)
    this.liveSeq = 0
    this.tracked = null
    this.changes = []
    // This box's own reason to keep the screen on.
    this.keepScreenOn = screenReason(DICTATION)

    // The user's own edits, followed through the dictated words.
    const box = this.box()
    if (box) {
      this.onInput = () => this.edited()
      this.onSubmit = () => this.sent()
      box.addEventListener("input", this.onInput)
      if (box.form) box.form.addEventListener("submit", this.onSubmit)
    }
    if (this.strip) {
      this.strip.addEventListener("mousedown", event => {
        if (event.target.closest("button")) event.preventDefault()
      })
    }

    // The box keeps the focus, so the keyboard stays open on a phone.
    this.button.addEventListener("mousedown", event => {
      if (document.activeElement === this.box()) event.preventDefault()
    })
    // A long press is push-to-talk, not a request to select or copy.
    this.button.addEventListener("contextmenu", event => event.preventDefault())
    this.button.addEventListener("pointerdown", event => {
      this.note("pointerdown")
      if (event.button !== 0) return
      this.forgetLift()
      this.pressedAt = performance.now()
      this.startedByPress = false
      this.liftPending = false
      this.stopWhenListening = false
      if (this.state === "idle" || this.state === "error") {
        this.startedByPress = true
        this.mode = "pressed"
        this.start()
        // Still pressed after HOLD_MS: it is a hold, and letting go stops.
        this.later("hold", HOLD_MS, () => {
          if (this.pressedAt && this.mode === "pressed" && this.state !== "idle" && this.state !== "error") {
            this.mode = "hold"
            this.updatePanel()
          }
        })
      }
    })
    const ended = (kind, event) => {
      this.note(event.type)
      // On a touch screen only the end of a press lets audio start.
      this.resumeAudio()
      // A touch that ends after its pointer did, as every one does, is
      // already dealt with; only one whose pointer was cancelled is not.
      if (kind === "lift" && !this.liftPending) return
      const held = Boolean(this.pressedAt) && performance.now() - this.pressedAt > HOLD_MS
      const {action, mode, waitForLift} = pressEnd({
        kind,
        held,
        state: this.state,
        mode: this.mode,
        startedByPress: this.startedByPress,
      })
      // After a cancel the finger is still down, and the press goes on.
      if (!waitForLift) this.pressedAt = null
      this.liftPending = waitForLift
      // The Android app sees the finger leave even when the page does not.
      if (kind === "cancel" && waitForLift) this.watchLift()
      if (mode !== this.mode) {
        this.mode = mode
        this.updatePanel()
      }
      if (action === "stop") {
        rememberHeld()
        this.stop(event.type === "app-release" ? "app-release" : kind === "lift" ? "lift" : "release")
      } else if (action === "stopWhenListening") {
        this.stopWhenListening = true
      }
    }
    this.button.addEventListener("pointerup", event => ended("up", event))
    // The browser took the pointer away, which is not a release: on Android
    // it does so when the window loses focus for a moment with the finger
    // still down. The recording goes on, and the finger leaving the screen
    // ends it: touchend, when the browser still reports it, or the Android
    // app's word. If neither comes, the panel says to tap to stop.
    this.button.addEventListener("pointercancel", event => ended("cancel", event))
    this.button.addEventListener("touchend", event => ended("lift", event), {passive: true})
    // The whole touch was cancelled: no touchend will come. Only the
    // Android app can still say when the finger lifts.
    this.button.addEventListener(
      "touchcancel",
      event => {
        this.note(event.type)
        this.liftPending = false
        if (!this.watchingLift) this.pressedAt = null
      },
      {passive: true}
    )
    // The app says the finger has left the screen.
    this.appLifted = () => {
      if (!this.watchingLift) return
      this.watchingLift = false
      this.liftPending = true
      ended("lift", {type: "app-release"})
    }

    if (this.panel) {
      this.panelStop = this.panel.querySelector("[data-dictation-panel-stop]")
      this.panelHint = this.panel.querySelector("[data-dictation-hint]")
      this.panelTip = this.panel.querySelector("[data-dictation-tip]")
      this.panelTime = this.panel.querySelector("[data-dictation-panel-time]")
      this.panel.addEventListener("contextmenu", event => event.preventDefault())
      // As with the button, the box keeps the focus.
      this.panelStop.addEventListener("mousedown", event => {
        if (document.activeElement === this.box()) event.preventDefault()
      })
      this.panelStop.addEventListener("click", () => {
        this.resumeAudio()
        this.note("panel-click")
        if (this.panelStop.dataset.stop !== "true") return
        if (this.state === "listening") this.stop("panel")
        else if (this.state === "starting") this.cancel("Dictation cancelled")
      })
    }
    this.button.addEventListener("click", () => {
      this.note("click")
      this.resumeAudio()
      if (this.startedByPress) {
        this.startedByPress = false
        return
      }
      if (this.state === "listening") this.stop("button")
      else if (this.state === "starting" || this.state === "transcribing") this.cancel("Dictation cancelled")
      else if (this.state === "idle" || this.state === "error") {
        // From the keyboard, or a click with no press before it.
        this.mode = "tap"
        this.start()
      }
    })

    // In the capture phase, so that while dictating an Escape goes no
    // further: on a session page the terminal would pass it to the agent.
    this.escape = event => {
      if (event.key !== "Escape" || this.state === "idle" || this.state === "error") return
      event.preventDefault()
      event.stopImmediatePropagation()
      this.cancel("Dictation cancelled")
    }
    document.addEventListener("keydown", this.escape, true)

    // A phone stops the microphone when the page goes to the background:
    // what was said so far is transcribed.
    this.hidden = () => {
      this.note(`visibility-${document.visibilityState}`)
      if (document.visibilityState === "hidden" && touch() && this.state === "listening") this.stop("hidden")
    }
    document.addEventListener("visibilitychange", this.hidden)

    // Push-to-talk from a key or the app (assets/js/ptt.js).
    this.holder = null
    holdMounted(this)

    // The assistant gesture, in the box of Joseph's conversation only.
    this.assisting = null
    if (this.el.dataset.assist) assistMounted(this)
  },

  destroyed() {
    hooks.delete(this)
    holdDestroyed(this)
    assistDestroyed(this)
    document.removeEventListener("keydown", this.escape, true)
    const box = this.box()
    if (box && this.onInput) box.removeEventListener("input", this.onInput)
    if (box && box.form && this.onSubmit) box.form.removeEventListener("submit", this.onSubmit)
    window.clearTimeout(this.learnTimer)
    if (this.correcting) this.correcting.channel.leave()
    document.removeEventListener("visibilitychange", this.hidden)
    // Before anything that could fail: this box wants the screen no more.
    this.keepScreenOn(false)
    // The box went with a recording in hand, as a task's does when the
    // task ends. Nothing is left on the page to say so but the toast.
    if (this.state === "listening" || this.state === "transcribing")
      showToast("The dictation was discarded, because its message box has gone.")
    if (this.state !== "idle") this.cancel()
  },

  box() {
    return document.getElementById(this.el.dataset.box)
  },

  // A push-to-talk key, or a button the app hears, went down (`source` is
  // "key" or "app-<name>"). It starts a dictation, or holds one a tap
  // started, as a hold on the button would.
  holdDown(source) {
    const {action, owner} = holdEdge({edge: "down", source, state: this.state, owner: this.holder})
    this.holder = owner
    if (action === "start") {
      this.forgetLift()
      this.pressedAt = null
      this.startedByPress = false
      this.liftPending = false
      this.mode = "hold"
      this.start()
      this.note(`${source}-down`)
    } else if (action === "take") {
      this.note(`${source}-down`)
      this.mode = "hold"
      this.stopWhenListening = false
      this.updatePanel()
    }
  },

  // That key or button came up: the dictation it holds stops.
  holdUp(source) {
    this.resumeAudio()
    const {action, owner} = holdEdge({edge: "up", source, state: this.state, owner: this.holder})
    this.holder = owner
    if (action === "stop") {
      rememberHeld()
      this.stop(`${source}-up`)
    } else if (action === "stopWhenListening") {
      this.note(`${source}-up`)
      this.stopWhenListening = true
    }
  },

  // The phone's assistant gesture (assist.js): a dictation that a pause
  // ends. One already going on is left as it is. If a gesture started it,
  // the app is told again how it stands: its screen shows a new gesture as
  // one that has yet to begin.
  assist({locked = false} = {}) {
    if (this.state !== "idle" && this.state !== "error") {
      if (!this.assisting) return
      this.assisting.locked = locked === true
      const heard = this.state === "transcribing" || (this.state === "listening" && this.samples > 0)
      if (heard) report(this, this.state, this.assisting.words)
      return
    }
    const box = this.box()
    // What the last gesture left in the box, unsent and untouched, is not
    // a draft: this one's words take its place.
    if (leftFromGesture(this)) {
      this.write(box, "", 0)
      this.tracked = null
      this.hideStrip()
    }
    boxTouched(this)
    this.assisting = {wasEmpty: !box || box.value.trim() === "", locked: locked === true}
    this.pause = pauseWatch({}, {quiet: ms => this.askTurn(ms), speech: () => this.spokeAgain()})
    this.forgetLift()
    this.pressedAt = null
    this.startedByPress = false
    this.liftPending = false
    this.mode = "assist"
    this.start()
    this.note("assist")
  },

  // Stops listening, or as soon as the microphone has opened if it has not
  // yet, and keeps what was said.
  stopListening(why) {
    if (this.state === "starting") this.stopWhenListening = true
    else this.stop(why)
  },

  // The assistant's dictation is over without words to send.
  unassist(state, text) {
    if (!this.assisting) return
    this.assisting = null
    this.pause = null
    report(this, state, text)
  },

  // Asks the Android app to say when the finger of a cancelled press
  // leaves the screen.
  watchLift() {
    this.watchingLift = watchRelease(this.appLifted)
    if (this.watchingLift) this.note("watch-release")
  },

  forgetLift() {
    if (!this.watchingLift) return
    this.watchingLift = false
    unwatchRelease(this.appLifted)
  },

  setState(state) {
    this.state = state
    this.keepScreenOn(state === "listening" || state === "transcribing")
    // A dictation that has ended is held by nothing.
    if (state === "idle" || state === "error") this.holder = null
    // Reading aloud (read_aloud.js) stops while the microphone is open.
    window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state}}))
    // The app is told "listening" when the first sound comes (captured).
    if (this.assisting && state === "transcribing") report(this, state)
    this.button.dataset.state = state
    const label =
      state === "listening" || state === "starting"
        ? "Stop dictating"
        : state === "transcribing"
          ? "Transcribing: tap to cancel"
          : "Dictate"
    this.button.setAttribute("aria-label", label)
    this.button.title =
      state === "listening" || state === "starting"
        ? "Stop dictating (Escape throws it away)"
        : state === "transcribing"
          ? "Transcribing (tap or Escape to cancel)"
          : "Dictate: tap, or hold to talk"
    this.updatePanel()
  },

  // The panel over the box, on a touch screen only.
  updatePanel() {
    if (!this.panel) return
    const text =
      touch() &&
      panelText({state: this.state, mode: this.mode, heldBefore: heldBefore(), waiting: Boolean(this.attempt?.notice)})
    if (!text) {
      this.panel.hidden = true
      if (this.panelTime) this.panelTime.textContent = ""
      return
    }
    this.panel.dataset.state = this.state
    this.panel.dataset.mode = this.mode
    this.panelHint.textContent = text.hint
    this.panelTip.textContent = text.tip
    this.panelStop.dataset.stop = String(text.stop)
    this.panelStop.disabled = !text.stop
    this.panelStop.setAttribute("aria-label", text.stop ? "Stop dictating" : text.hint)
    this.panel.hidden = false
  },

  say(text) {
    // Cleared first, so the same words are read out again.
    this.status.textContent = ""
    window.setTimeout(() => (this.status.textContent = text), 50)
  },

  // A short note in the message box that goes by itself: the correction
  // pass did less than it should, which is no error.
  hint(text) {
    if (!this.message || !text || !this.message.hidden) return
    this.message.textContent = text
    this.message.hidden = false
    window.clearTimeout(this.hintTimer)
    this.hintTimer = window.setTimeout(() => {
      if (this.message.textContent === text) this.message.hidden = true
    }, 4000)
  },

  // The error stays until the microphone is pressed again, so there is
  // time to follow the instructions in it.
  showError(reason) {
    const text = MESSAGES[reason] || reason
    this.unassist("error", text)
    this.setState("error")
    this.say(text)
    if (this.message) {
      this.message.textContent = text
      this.message.hidden = false
    }
  },

  hideError() {
    if (this.message) this.message.hidden = true
  },

  // Says that there is no connection and that the recording is kept. Once
  // the recording has stopped the user may try again or discard it. While
  // it goes on, a phone's panel says it (dictation_panel.js), which lies
  // where the message would.
  showWaiting() {
    const attempt = this.attempt
    if (!attempt) return
    const listening = this.state === "listening"
    const text = listening
      ? "No connection to the server. The recording goes on and is sent when the connection is back."
      : `No connection to the server. The recording is kept for ${KEEP_MS / 60_000} minutes and sent when the connection is back.`
    if (!attempt.notice) this.say(text)
    attempt.notice = true
    // Over the lock screen the app's own screen covers the page, and all
    // it can show of this is what went wrong. So the gesture's part ends
    // here: the app says that the recording is kept, and the words go in
    // the box for the user to send, as any dictation's do.
    if (!listening && this.assisting && this.assisting.locked)
      this.unassist(
        "error",
        `No connection to the server. Your recording is kept for ${KEEP_MS / 60_000} minutes, and its words go in the message box when the connection is back. Unlock the phone to try again or to discard it.`
      )
    this.updatePanel()
    if (!this.message) return
    if (listening && this.panel && !this.panel.hidden) return this.hideError()
    const words = document.createElement("span")
    words.textContent = text
    this.message.replaceChildren(words)
    if (!listening) {
      const choice = (name, label, css, fun) => {
        const button = document.createElement("button")
        button.type = "button"
        button.dataset[name] = ""
        button.className = `cursor-pointer rounded-full px-2.5 py-1 text-xs hover:bg-fill pointer-coarse:py-2 ${css}`
        button.textContent = label
        // As with the microphone, the box keeps the focus.
        button.addEventListener("mousedown", event => event.preventDefault())
        button.addEventListener("click", fun)
        return button
      }
      const row = document.createElement("span")
      row.className = "mt-1.5 flex justify-end gap-1"
      row.append(
        choice("dictationDiscard", "Discard", "text-ink-muted hover:text-ink", () => this.cancel("Recording discarded")),
        choice("dictationRetry", "Try again", "font-semibold text-ink", () => this.retry())
      )
      this.message.append(row)
    }
    this.message.hidden = false
  },

  hideWaiting() {
    const attempt = this.attempt
    if (!attempt || !attempt.notice) return
    attempt.notice = false
    this.hideError()
    this.updatePanel()
  },

  later(name, ms, fun) {
    window.clearTimeout(this.timers[name])
    this.timers[name] = window.setTimeout(fun, ms)
  },

  clearTimers() {
    Object.values(this.timers).forEach(t => window.clearTimeout(t))
    this.timers = {}
    window.clearInterval(this.tick)
  },

  // The token for the dictation's channel, asked for over the LiveView
  // and asked for again if the LiveView reconnects meanwhile
  // (token_request.js). The ask is the attempt's own, so that only what
  // ends that attempt drops it.
  token(attempt) {
    if (attempt.request) attempt.request.drop()
    const request = requestToken(reply => this.pushEvent("dictation_token", {}, reply), {timeoutMs: TOKEN_MS})
    attempt.request = request
    return request.promise.finally(() => {
      if (attempt.request === request) attempt.request = null
    })
  },

  // The LiveView is connected again: an ask for the token may be lost, and
  // a recording that waits for its next try need not wait any longer.
  reconnected() {
    const attempt = this.attempt
    if (!attempt) return
    if (attempt.request) {
      this.note("token-again")
      attempt.request.again()
    } else if (this.timers.retry) {
      this.retry()
    }
  },

  resumeAudio() {
    if (this.context && this.context.state !== "running" && this.context.state !== "closed") {
      this.context.resume().catch(() => {})
    }
  },

  async start() {
    this.hideError()
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || !window.AudioWorkletNode) {
      this.showError("insecure")
      return
    }
    // Everything this dictation starts checks that it is still the one in
    // hand; a cancel or a failure clears it. The server knows the
    // recording by its ID, on every connection it makes, and is told how
    // long ago it began.
    const attempt = {id: newId(), began: Date.now(), request: null, lostAt: null, tries: 0, notice: false}
    this.attempt = attempt
    this.stopWhenListening = false
    const current = () => this.attempt === attempt
    this.setState("starting")
    this.frames = []
    this.framesSent = 0
    this.samples = 0
    this.joined = false
    this.turns = false
    this.turnSeq = 0
    this.stopWhy = null
    this.stopSent = false
    // The server says it again at the join. Until then the page keeps to
    // what it was drawn with, so a recording with no connection ends too.
    this.maxSeconds = Number(this.el.dataset.maxSeconds) || MAX_SECONDS
    this.selection = this.selectionOf(this.box())
    this.liveSeq = 0
    clearLive(this.live)
    this.trace = []
    this.traceFrom = performance.now()
    this.note("start")

    // iOS only lets the audio start inside a press, so it is made here and
    // resumed again on the press's end and once the microphone is open.
    try {
      this.context = new AudioContext()
      this.resumeAudio()
    } catch (_error) {
      this.showError("insecure")
      this.attempt = null
      return
    }

    // The stream is kept the moment it comes, so a cancel in the meantime
    // can still let the microphone go.
    // A stream kept from the last dictation is used again, so that the
    // browser has nothing to ask.
    const kept = hold.take()
    if (kept) this.note("stream-reused")
    const media = (kept
      ? Promise.resolve(kept)
      : navigator.mediaDevices.getUserMedia({
          audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1},
        })
    ).then(stream => {
      if (!current()) {
        hold.keep(stream)
        throw new Error("cancelled")
      }
      this.stream = stream
      stream.getAudioTracks().forEach(track => {
        if (watched.has(track)) return
        watched.add(track)
        track.addEventListener("ended", () => {
          this.note("track-ended")
          if (this.stream === stream && current() && this.state === "listening") this.stop("track_ended")
        })
      })
      return stream
    })

    // The token is asked for while the microphone opens, and the
    // recording starts without it: the frames wait in this.frames until
    // the channel has joined, so the first words are kept however long the
    // token takes. A token that does not come while the microphone is
    // still opening fails the dictation, which has recorded nothing. Once
    // it records, the page tries again (connect).
    const token = this.token(attempt)
    const giveUp = error => {
      if (current() && this.state !== "starting") return
      // Whichever came first, the other is let go too.
      media.then(stopTracks, () => {})
      if (!current()) return
      this.abandon()
      if (error.name === "NotAllowedError" || error.name === "SecurityError") this.showError(deniedMessage())
      else if (error.name === "NotFoundError" || error.name === "OverconstrainedError") this.showError("no_microphone")
      else this.showError(error.message || "connection")
    }
    token.catch(giveUp)
    try {
      await media
      if (!current()) return
      this.resumeAudio()
      await this.context.audioWorklet.addModule(worklet())
    } catch (error) {
      return giveUp(error)
    }
    if (!current()) return

    this.node = new AudioWorkletNode(this.context, "joseph-capture", {
      numberOfOutputs: 1,
      processorOptions: {sampleRate: this.context.sampleRate},
    })
    this.node.port.onmessage = ({data}) => current() && this.captured(data)
    this.source = this.context.createMediaStreamSource(this.stream)
    this.source.connect(this.node)
    // A node that leads nowhere may not be run; this one writes silence.
    this.node.connect(this.context.destination)

    this.startedAt = performance.now()
    this.note("listening")
    this.setState("listening")
    this.say("Listening")
    // The Android app buzzes for the assistant's dictation itself, when it
    // hears "listening" (assist.js), as a page cannot over the lock screen.
    if (!(this.assisting && inApp())) buzz(15)
    const showTime = () => {
      const ms = performance.now() - this.startedAt
      const text = clock(ms / 1000)
      if (this.time) this.time.textContent = text
      if (this.panelTime && !this.panel.hidden) this.panelTime.textContent = text
      // The length is counted in the audio that came (captured). When the
      // audio stalls, the clock ends the recording, and with it the hold
      // on the microphone and the screen.
      if (ms > this.maxSeconds * 1000 + CLOCK_SLACK_MS) this.stop("clock")
    }
    showTime()
    this.tick = window.setInterval(showTime, 250)

    this.connect(token)
    if (this.stopWhenListening) {
      this.stopWhenListening = false
      this.stop("early_release")
    }
    this.later("audio", AUDIO_START_MS, () => {
      if (current() && this.state === "listening" && this.context && this.context.state !== "running")
        this.failed("audio_suspended")
    })
  },

  // Opens this dictation's channel and sends it all the page holds: every
  // frame from the first, and the stop if the recording has ended. After
  // a lost connection (lost) it is called again, with a new token and a
  // new join, because the server's half of the old one is gone.
  connect(token) {
    if (this.expired()) return this.failed("gone")
    const attempt = this.attempt
    const current = () => this.attempt === attempt
    ;(token || this.token(attempt)).then(
      key => {
        if (!current()) return
        // The token may have been as long in coming as the recording may
        // wait. A join now could take the device's dictation from a newer
        // one in another tab.
        if (this.expired()) return this.failed("gone")
        // The server is told when the assistant gesture started this
        // dictation: its words then come with a nonce for the app to sign
        // once the phone is unlocked (assist.js). It is also told how long
        // ago the recording began: audio for that long may come at once,
        // and of two recordings of the device the later one wins.
        const assist = Boolean(this.assisting)
        const channel = userSocket().channel(`dictation:${attempt.id}`, () => ({
          token: key,
          session: this.el.dataset.session || null,
          assist,
          age: Date.now() - attempt.began,
        }))
        this.channel = channel
        const dictation = {channel}
        // Only the channel in hand speaks for the dictation: one that was
        // dropped may still be heard from.
        const here = () => current() && this.channel === channel
        channel.on("final", payload => here() && this.finished(dictation, payload))
        channel.on("corrections", payload => this.corrected(dictation, payload))
        channel.on("error", ({reason}) => here() && this.failed(reason))
        channel.on("interim", payload => here() && this.interim(payload))
        channel.on("turn", payload => here() && this.turned(payload))
        // The server took all a dictation may hold and is transcribing it.
        channel.on("limit", () => here() && this.atLimit())
        channel.onError(() => {
          if (here()) return this.lost()
          // A channel kept after the text, for the corrections or a quick
          // answer, has lost what it waited for. Left alone it would join
          // again by itself as a new dictation of this device, and take
          // the place of the one the user makes next.
          if (this.correcting === dictation) this.corrected(dictation, {})
          channel.leave()
        })
        channel
          .join()
          .receive("ok", ({max_seconds, turn, quick}) => {
            if (!here()) return
            if (this.expired()) return this.failed("gone")
            this.joined = true
            this.note("joined")
            // A recording that has stopped counts its wait from the first
            // loss, so that a connection that comes and goes has an end.
            if (this.state === "listening") {
              attempt.lostAt = null
              attempt.tries = 0
            }
            this.hideWaiting()
            this.maxSeconds = max_seconds
            this.turns = turn === true
            // Whether the server offers a quick answer over the lock screen
            // (assist.js).
            dictation.quick = quick === true
            this.frames.slice(this.framesSent).forEach(f => this.send(f))
            // The server starts no more live passes, so none holds up the
            // final one while the last of the audio comes.
            if (this.stopWhy) channel.push("stopping", {why: this.stopWhy, trace: this.trace})
            if (this.stopSent) this.pushStop()
          })
          .receive("error", ({reason}) => here() && this.failed(reason))
          .receive("timeout", () => here() && this.lost(true))
      },
      error => {
        if (!current()) return
        if (error.message === "connection") this.lost(true)
        else this.failed(error.message || "connection")
      }
    )
  },

  // The connection went, or did not come (`slow`: the page waited for it),
  // and the server's half of the dictation with it. The recording is still
  // here, so the page tries again after a moment, and says why no text
  // comes once it has waited or has failed twice running. Only what is a
  // matter of the connection comes here: a dictation the server refused
  // or another one replaced has failed.
  lost(slow = false) {
    const attempt = this.attempt
    if (attempt === null) return
    this.note("lost")
    if (this.channel) this.channel.leave()
    this.channel = null
    if (attempt.request) attempt.request.drop()
    attempt.request = null
    this.joined = false
    this.framesSent = 0
    // The new channel's live text counts from one again.
    this.liveSeq = 0
    clearLive(this.live)
    window.clearTimeout(this.timers.final)
    attempt.lostAt ??= Date.now()
    if (this.expired()) return this.failed("gone")
    if (slow || attempt.tries > 0) this.showWaiting()
    const wait = RETRY_MS[Math.min(attempt.tries, RETRY_MS.length - 1)]
    attempt.tries++
    this.later("retry", wait, () => this.retry())
  },

  // Tries the connection now: it is time, the user asked ("Try again") or
  // the LiveView is connected again.
  retry() {
    if (this.attempt === null || this.joined) return
    window.clearTimeout(this.timers.retry)
    delete this.timers.retry
    if (this.channel) this.channel.leave()
    this.channel = null
    this.connect()
  },

  // Whether a recording that has stopped has waited for its connection
  // as long as it may. The clock is the wall's, which a sleeping phone
  // does not stop.
  expired() {
    const lostAt = this.attempt?.lostAt ?? null
    return this.state === "transcribing" && lostAt !== null && Date.now() - lostAt > KEEP_MS
  },

  captured({samples, level: value, last}) {
    this.button.style.setProperty("--level", value.toFixed(3))
    if (this.panel) this.panel.style.setProperty("--level", value.toFixed(3))
    if (samples.length > 0 && !this.stopSent) {
      // The app buzzes when it hears "listening", and the user speaks at
      // the buzz. The graph is built a moment before any sound comes
      // through it, and a word said in that moment would be lost.
      if (this.assisting && this.samples === 0 && this.state === "listening") report(this, "listening")
      const f = frame(this.frames.length, samples)
      this.frames.push(f)
      this.samples += samples.length
      if (this.joined) this.send(f)
      // The assistant's dictation ends at a pause.
      if (this.pause && this.state === "listening") {
        const heard = this.pause.feed(value, (samples.length / RATE) * 1000)
        if (heard === "pause") this.stop("pause")
        else if (heard === "nothing") {
          this.noteHeard()
          this.cancel("Nothing was heard")
        }
        else if (heard === "limit") {
          this.assisting.limited = true
          this.stop("assist_limit")
        }
      }
    }
    // The length is counted in samples, which a slow or hidden tab cannot
    // make late.
    if (this.maxSeconds && this.samples >= (this.maxSeconds - 0.5) * RATE && this.state === "listening") this.stop("max_length")
    if (last) this.sendStop()
  },

  // A short quiet after speech in a dictation that a pause ends: the
  // server is asked whether the sentence sounded finished, when it has a
  // turn model (the join said so). The quiet's length goes with it, so
  // that the model hears the speech and not the quiet after it.
  askTurn(quietMs) {
    if (!this.turns || !this.joined || this.state !== "listening") return
    this.turnSeq++
    this.channel.push("quiet", {seq: this.turnSeq, ms: Math.round(quietMs)})
    this.note(`quiet-${this.turnSeq}`)
  },

  // Speech began again after such a quiet. The server only logs it, as
  // what became of its verdict.
  spokeAgain() {
    if (!this.turns || !this.joined || this.turnSeq === 0) return
    this.channel.push("speech", {})
  },

  // The server's verdict on the latest quiet: how long this pause must
  // last. Without one the pause is as long as it always was.
  turned({seq, verdict, wait}) {
    if (!this.pause || this.state !== "listening" || seq !== this.turnSeq) return
    if (!TURN_VERDICTS.includes(verdict)) return
    if (this.pause.setQuiet(wait ?? null)) this.note(`turn-${verdict}`)
  },

  // Live text: newer than what is shown, and only until the final text.
  interim(payload) {
    if (!accept(this.liveSeq, this.state, payload)) return
    this.liveSeq = payload.seq
    this.note(`interim-${payload.seq}`)
    renderLive(this.live, payload)
    // Over the lock screen the app's own screen shows the words.
    if (this.assisting) {
      const text = [payload.stable, payload.tentative].map(part => (part || "").trim()).filter(Boolean).join(" ")
      if (text) {
        this.assisting.words = text
        report(this, this.state, text)
      }
    }
  },

  send(buffer) {
    this.channel.push("audio", buffer)
    this.framesSent++
  },

  // What ended the recording, and what the button and the page saw
  // before it, goes to the server's log with "stopping": event names and
  // times only, never words. It is how a stop nobody asked for is found.
  note(what) {
    if (!this.trace) return
    const at = Math.round(performance.now() - this.traceFrom)
    this.trace.push(`${what}@${at}`)
    if (this.trace.length > TRACE_MAX) this.trace.shift()
  },

  // What the pause watch heard, for the trace: the speech and how much of
  // it was clear, in milliseconds, and the room's level and the loudest
  // frame's, in thousandths. It is how its levels can be checked against
  // a real phone's.
  noteHeard() {
    if (!this.pause) return
    const {speechMs, clearMs, floor, peak} = this.pause.heard()
    const milli = level => Math.round(level * 1000)
    this.note(`heard-s${Math.round(speechMs)}-c${Math.round(clearMs)}-f${milli(floor)}-p${milli(peak)}`)
  },

  stop(why) {
    if (this.state !== "listening") return
    this.noteHeard()
    this.note(`stop-${why}`)
    this.forgetLift()
    window.clearInterval(this.tick)
    buzz(10)
    if (this.time) this.time.textContent = ""
    if (this.panelTime) this.panelTime.textContent = ""
    this.setState("transcribing")
    this.say("Transcribing")
    // The server starts no more live passes, so none holds up the final
    // one while the last of the audio comes. A channel that has yet to
    // join is told when it does (connect).
    this.stopWhy = why
    if (this.joined) this.channel.push("stopping", {why, trace: this.trace})
    // The wait for a connection that is away counts from here.
    const attempt = this.attempt
    if (attempt.lostAt !== null) attempt.lostAt = Date.now()
    if (attempt.notice) this.showWaiting()
    this.later("tail", TAIL_MS, () => {
      if (this.node) {
        this.node.port.postMessage("flush")
        // A worklet that does not answer (a suspended context) is not
        // waited for: the frames already here are sent.
        this.later("flush", FLUSH_MS, () => this.sendStop())
      } else {
        this.sendStop()
      }
    })
  },

  // The server stopped by itself at the longest a dictation may be.
  atLimit() {
    if (this.state !== "listening" && this.state !== "transcribing") return
    this.stopSent = true
    this.clearTimers()
    this.release()
    if (this.time) this.time.textContent = ""
    this.setState("transcribing")
    this.say("That is as long as a dictation may be. Transcribing")
    this.waitForText()
  },

  sendStop() {
    if (this.stopSent || this.state !== "transcribing") return
    this.stopSent = true
    window.clearTimeout(this.timers.flush)
    this.release()
    if (this.frames.length === 0) {
      this.cancel()
      return
    }
    // A channel that has yet to join is sent the stop when it does.
    if (this.joined) this.pushStop()
  },

  // Tells the channel that it has every frame, and waits for the text. A
  // stop that gets no answer is a lost connection.
  pushStop() {
    const channel = this.channel
    const here = () => this.channel === channel
    channel
      .push("stop", {last: this.frames.length - 1})
      .receive("error", ({reason}) => here() && this.failed(reason || "frames_missing"))
      .receive("timeout", () => here() && this.lost(true))
    this.waitForText()
  },

  // Whisper takes up to 30 s and a second for each second of audio, and
  // twice that when its first text is refused and the audio goes through
  // once more. The page waits a little longer than that.
  waitForText() {
    const seconds = this.samples / RATE
    this.later("final", 75_000 + 2 * seconds * 1000, () => this.failed("timeout"))
  },

  finished(dictation, {text, correcting, proof}) {
    const box = this.box()
    text = (text || "").trim()
    if (box && text) {
      const {start, end} = this.selectionNow(box)
      const {value, caret} = insertText(box.value, start, end, text)
      this.write(box, value, caret)
      this.hideStrip()
      this.tracked = {dictation, segment: {start: caret - text.length, text}, dictated: text}
    }
    const words = text ? text.split(/\s+/).length : 0
    this.say(words === 0 ? "Nothing was heard" : words === 1 ? "Inserted 1 word" : `Inserted ${words} words`)
    // This dictation is over and the next one may start, but its channel
    // stays open for the corrections, for a while.
    if (correcting && text) {
      if (this.correcting) this.correcting.channel.leave()
      this.correcting = dictation
      this.channel = null
      window.clearTimeout(this.correctionsTimer)
      this.correctionsTimer = window.setTimeout(() => this.corrected(dictation, {}), CORRECTIONS_MS)
    }
    const assisting = this.assisting
    const faint = this.pause ? this.pause.heard().faint : false
    // A gesture over the lock screen may ask the server for a quick answer
    // (assist.js), on this dictation's channel, which stays open for it.
    const quick = assisting && assisting.locked && dictation.quick && text ? () => this.askQuick(dictation) : null
    if (quick) this.channel = null
    this.assisting = null
    this.pause = null
    this.abandon()
    this.setState("idle")
    if (assisting) {
      assistFinished(this, {text, wasEmpty: assisting.wasEmpty, limited: assisting.limited, faint, quick, proof})
    }
    // The channel was kept and nothing was asked on it.
    if (quick && !dictation.asking && this.correcting !== dictation) dictation.channel.leave()
  },

  // Asks the server whether it may answer the dictation's words over the
  // lock screen (Joseph.QuickAnswers). It judges the text it wrote down
  // itself, so no words go with the question. Resolves to its reply,
  // {lane: "quick", answer} or {lane: "unlock"}, or to null when none
  // comes in time.
  askQuick(dictation) {
    dictation.asking = true
    return new Promise(resolve => {
      const done = reply => {
        if (!dictation.asking) return
        dictation.asking = false
        if (this.correcting !== dictation) dictation.channel.leave()
        resolve(reply)
      }
      dictation.channel
        .push("quick", {}, QUICK_WAIT_MS)
        .receive("ok", done)
        .receive("error", () => done(null))
        .receive("timeout", () => done(null))
    })
  },

  corrected(dictation, {text, changes, fallback}) {
    if (this.correcting !== dictation) return
    this.correcting = null
    window.clearTimeout(this.correctionsTimer)
    // A quick question still waiting for its answer keeps the channel.
    if (!dictation.asking) dictation.channel.leave()
    if (fallback) this.hint(fallbackHint(fallback))
    const box = this.box()
    const tracked = this.tracked
    if (!box || !text || !changes || changes.length === 0) return
    if (!tracked || tracked.dictation !== dictation || tracked.segment.text !== tracked.dictated || !intact(tracked.segment, box.value)) {
      this.say("Corrections skipped: the dictated text was changed")
      return
    }
    const old = tracked.segment
    const next = replace(box.value, old, text)
    const before = box.value
    this.write(box, next.value, this.caretAfter(box, old, text.length - old.text.length))
    boxCorrected(this, before, box.value)
    tracked.segment = next.segment
    tracked.dictated = text
    this.changes = changes.map(c => ({...c}))
    this.showStrip()
    this.say(changes.length === 1 ? `Corrected ${changes[0].from} to ${changes[0].to}` : `Made ${changes.length} corrections`)
  },

  // Writes the box's value as the hook's own change, which the edit
  // tracking leaves alone, and tells the Composer hook.
  write(box, value, caret) {
    this.ours = true
    box.value = value
    if (caret !== null && caret !== undefined) box.setSelectionRange(caret, caret)
    box.dispatchEvent(new Event("input", {bubbles: true}))
    this.ours = false
    this.known = box.value
  },

  // Where the caret goes when the segment's length changes by `delta`: it
  // moves along if it was after the segment.
  caretAfter(box, segment, delta) {
    const caret = box.selectionEnd
    return caret >= segment.start + segment.text.length ? caret + delta : caret
  },

  edited() {
    if (!this.ours) boxTouched(this)
    if (this.ours || !this.tracked) return
    const box = this.box()
    const segment = follow(this.tracked.segment, this.known ?? box.value, box.value)
    this.known = box.value
    if (!segment) {
      this.tracked = null
      this.hideStrip()
      return
    }
    if (segment.text !== this.tracked.segment.text) {
      // The chips' places no longer hold.
      this.hideStrip()
      window.clearTimeout(this.learnTimer)
      this.learnTimer = window.setTimeout(() => this.learn(), 2000)
    }
    this.tracked.segment = segment
  },

  sent() {
    boxTouched(this)
    window.clearTimeout(this.learnTimer)
    this.learn()
    this.tracked = null
    this.hideStrip()
  },

  // Words retyped in the dictated text, for the server to learn.
  learn() {
    const tracked = this.tracked
    if (!tracked) return
    const pair = retyped(tracked.dictated, tracked.segment.text)
    tracked.dictated = tracked.segment.text
    if (pair) this.pushEvent("dictation_learn", {kind: "misheard", heard: pair.heard, meant: pair.meant})
  },

  showStrip() {
    const strip = this.strip
    if (!strip) return
    strip.replaceChildren()
    const label = document.createElement("span")
    label.className = "text-xs text-ink-muted"
    label.textContent = "Corrected:"
    strip.append(label)
    this.changes.forEach((change, index) => {
      if (change.undone) return
      const chip = document.createElement("button")
      chip.type = "button"
      chip.className = "dictation-chip glass-chip cursor-pointer text-xs"
      chip.setAttribute("aria-label", `Undo: put back ${change.from} for ${change.to}`)
      chip.title = "Undo this correction"
      const from = document.createElement("span")
      from.className = "dictation-chip-from"
      from.textContent = change.from
      const arrow = document.createElement("span")
      arrow.setAttribute("aria-hidden", "true")
      arrow.textContent = "→"
      const to = document.createElement("span")
      to.textContent = change.to
      const icon = document.createElement("span")
      icon.className = "hero-arrow-uturn-left size-3.5"
      icon.setAttribute("aria-hidden", "true")
      chip.append(from, arrow, to, icon)
      chip.addEventListener("click", () => this.undoChange(index))
      strip.append(chip)
    })
    const remaining = this.changes.filter(c => !c.undone).length
    if (remaining > 1) {
      const all = document.createElement("button")
      all.type = "button"
      all.className = "dictation-undo-all cursor-pointer rounded-full px-2 py-0.5 text-xs text-ink-muted hover:bg-fill hover:text-ink"
      all.textContent = "Undo all"
      all.addEventListener("click", () => this.undoAll())
      strip.append(all)
    }
    const keep = document.createElement("button")
    keep.type = "button"
    keep.className = "dictation-keep ms-auto grid size-6 cursor-pointer place-items-center rounded-full text-ink-muted hover:bg-fill hover:text-ink"
    keep.setAttribute("aria-label", "Keep the corrections")
    keep.title = "Keep the corrections"
    const x = document.createElement("span")
    x.className = "hero-x-mark size-4"
    x.setAttribute("aria-hidden", "true")
    keep.append(x)
    keep.addEventListener("click", () => this.hideStrip())
    strip.append(keep)
    strip.hidden = remaining === 0
  },

  hideStrip() {
    if (this.strip) {
      this.strip.hidden = true
      this.strip.replaceChildren()
    }
    this.changes = []
  },

  undoChange(index) {
    const box = this.box()
    const tracked = this.tracked
    const change = this.changes[index]
    const result = tracked && undo(box.value, tracked.segment, this.changes, index)
    if (!result) return this.hideStrip()
    const delta = change.from.length - change.to.length
    const caret = box.selectionEnd >= tracked.segment.start + change.at + change.to.length ? box.selectionEnd + delta : box.selectionEnd
    this.write(box, result.value, caret)
    tracked.segment = result.segment
    tracked.dictated = result.segment.text
    this.changes = result.changes
    this.pushEvent("dictation_learn", {kind: "undone", heard: change.from, meant: change.to})
    this.say(`Put back ${change.from}`)
    this.showStrip()
  },

  undoAll() {
    for (let i = this.changes.length - 1; i >= 0; i--) {
      if (!this.changes[i].undone) this.undoChange(i)
    }
    this.hideStrip()
  },

  failed(reason) {
    if (this.attempt === null) return
    // After a failure the stream may be the cause: ask for a new one.
    this.dropStream = true
    this.abandon()
    this.showError(reason)
  },

  cancel(said) {
    if (this.channel && this.joined) this.channel.push("cancel", {})
    this.unassist(said === "Nothing was heard" ? "nothing" : "idle")
    this.abandon()
    this.setState("idle")
    if (said) this.say(said)
  },

  // Everything of this dictation goes, its audio first.
  abandon() {
    const attempt = this.attempt
    this.attempt = null
    if (attempt && attempt.request) attempt.request.drop()
    if (attempt && attempt.notice) this.hideError()
    this.forgetLift()
    this.clearTimers()
    clearLive(this.live)
    this.release()
    this.frames = []
    if (this.channel) {
      this.channel.leave()
      this.channel = null
    }
    if (this.time) this.time.textContent = ""
    this.button.style.removeProperty("--level")
  },

  release() {
    if (this.dropStream) stopTracks(this.stream)
    else hold.keep(this.stream)
    this.dropStream = false
    this.stream = null
    if (this.source) this.source.disconnect()
    this.source = null
    if (this.node) {
      this.node.port.onmessage = null
      this.node.disconnect()
    }
    this.node = null
    if (this.context) this.context.close().catch(() => {})
    this.context = null
  },

  selectionOf(box) {
    if (!box) return null
    return {start: box.selectionStart, end: box.selectionEnd, value: box.value}
  },

  // Where the words go: where the caret was when dictation began, if the
  // box has not changed since; otherwise where the caret is now, or the end.
  selectionNow(box) {
    const saved = this.selection
    if (saved && saved.value === box.value) return saved
    if (document.activeElement === box) return {start: box.selectionStart, end: box.selectionEnd}
    return {start: box.value.length, end: box.value.length}
  },
}
