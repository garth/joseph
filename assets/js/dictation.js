// The microphone button in the message box (JosephWeb.ComposerComponents).
// The audio goes to the server over the "dictation:<id>" channel as 16 kHz
// PCM frames, and the text comes back and goes into the box. The audio is
// kept only in this page's memory and the server's, and only until the
// text arrives.
//
// A tap starts dictation and a second tap stops it. Holding the button
// for longer than HOLD_MS is push-to-talk: letting go stops it.
// Escape, or a tap while it transcribes, throws the dictation away.
//
// Every wait has an end: the token, the worklet's last frame and the
// text each have a timeout, and a dropped connection while the audio is
// on its way fails the dictation at once. The microphone is let go as
// soon as anything ends the dictation.

import {userSocket} from "./user_socket.js"
import {frame, insertText, clock, RATE} from "./pcm.js"
import {WORKLET} from "./capture_worklet.js"
import {inApp} from "./android.js"

const HOLD_MS = 300
const TOKEN_MS = 5000
// Recording goes on this long after a stop, so the last word is not cut.
const TAIL_MS = 250
const FLUSH_MS = 500
// How long the audio may take to start before the page says so.
const AUDIO_START_MS = 1500

let workletUrl = null
const worklet = () =>
  (workletUrl ||= URL.createObjectURL(new Blob([WORKLET], {type: "application/javascript"})))

const newId = () =>
  window.crypto && crypto.randomUUID
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`

const touch = () => window.matchMedia && window.matchMedia("(pointer: coarse)").matches

const MESSAGES = {
  busy: "Another dictation is open on this device.",
  replaced: "A newer dictation on this device took over from this one.",
  unauthorised: "This device is no longer logged in. Reload the page.",
  not_enabled: "Dictation is not set up on this server.",
  engine_down: "The speech engine is not running. Try again in a moment.",
  engine_failed: "The speech engine failed on this dictation. Try again.",
  timeout: "The speech engine took too long. Try again.",
  too_long: "That was longer than a dictation may be.",
  too_fast: "The audio came faster than speech can.",
  frames_missing: "Some of the audio was lost on the way. Try again.",
  bad_frame: "The audio could not be read.",
  no_microphone: "No microphone was found.",
  insecure: "The microphone needs the page to be served over HTTPS.",
  connection: "The connection to the server was lost. Try again.",
  audio_suspended: "The browser did not start the audio. Tap the microphone again.",
}

function deniedMessage() {
  if (inApp()) return "Joseph may not use the microphone. Allow it in the phone's settings, under Apps, Joseph, Permissions."
  if (/iPhone|iPad/.test(navigator.userAgent))
    return "The microphone was not allowed. Allow it when asked: iOS asks again each time the app opens."
  return "The microphone was not allowed. Allow it for this site in the browser's site settings."
}

function stopTracks(stream) {
  if (stream) stream.getTracks().forEach(track => track.stop())
}

export const Dictation = {
  mounted() {
    this.button = this.el.querySelector("[data-dictation-button]")
    this.status = this.el.querySelector("[data-dictation-status]")
    this.time = this.el.querySelector("[data-dictation-time]")
    this.message = document.getElementById(this.el.dataset.message)
    this.state = "idle"
    this.attempt = null
    this.timers = {}

    // The box keeps the focus, so the keyboard stays open on a phone.
    this.button.addEventListener("mousedown", event => {
      if (document.activeElement === this.box()) event.preventDefault()
    })
    this.button.addEventListener("pointerdown", event => {
      if (event.button !== 0) return
      this.pressedAt = performance.now()
      this.startedByPress = false
      if (this.state === "idle" || this.state === "error") {
        this.startedByPress = true
        this.start()
      }
    })
    this.button.addEventListener("pointerup", () => {
      // On a touch screen only the end of a press lets audio start.
      this.resumeAudio()
      const held = this.pressedAt && performance.now() - this.pressedAt > HOLD_MS
      this.pressedAt = null
      if (held && this.startedByPress && this.state === "listening") this.stop()
    })
    this.button.addEventListener("click", () => {
      this.resumeAudio()
      if (this.startedByPress) {
        this.startedByPress = false
        return
      }
      if (this.state === "listening") this.stop()
      else if (this.state === "starting" || this.state === "transcribing") this.cancel("Dictation cancelled")
      else if (this.state === "idle" || this.state === "error") this.start()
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
      if (document.visibilityState === "hidden" && touch() && this.state === "listening") this.stop()
    }
    document.addEventListener("visibilitychange", this.hidden)
  },

  destroyed() {
    document.removeEventListener("keydown", this.escape, true)
    document.removeEventListener("visibilitychange", this.hidden)
    if (this.state !== "idle") this.cancel()
  },

  box() {
    return document.getElementById(this.el.dataset.box)
  },

  setState(state) {
    this.state = state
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
  },

  say(text) {
    // Cleared first, so the same words are read out again.
    this.status.textContent = ""
    window.setTimeout(() => (this.status.textContent = text), 50)
  },

  // The error stays until the microphone is pressed again, so there is
  // time to follow the instructions in it.
  showError(reason) {
    const text = MESSAGES[reason] || reason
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

  later(name, ms, fun) {
    window.clearTimeout(this.timers[name])
    this.timers[name] = window.setTimeout(fun, ms)
  },

  clearTimers() {
    Object.values(this.timers).forEach(t => window.clearTimeout(t))
    this.timers = {}
    window.clearInterval(this.tick)
  },

  token() {
    return new Promise((resolve, reject) => {
      const timer = window.setTimeout(() => reject(new Error("connection")), TOKEN_MS)
      this.pushEvent("dictation_token", {}, reply => {
        window.clearTimeout(timer)
        if (reply && reply.token) resolve(reply.token)
        else reject(new Error((reply && reply.error) || "unauthorised"))
      })
    })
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
    // hand; a cancel or a failure clears it.
    const attempt = {}
    this.attempt = attempt
    const current = () => this.attempt === attempt
    this.setState("starting")
    this.frames = []
    this.sent = 0
    this.samples = 0
    this.joined = false
    this.stopSent = false
    this.selection = this.selectionOf(this.box())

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
    const media = navigator.mediaDevices
      .getUserMedia({audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1}})
      .then(stream => {
        if (!current()) {
          stopTracks(stream)
          throw new Error("cancelled")
        }
        this.stream = stream
        stream.getAudioTracks().forEach(track =>
          track.addEventListener("ended", () => {
            if (current() && this.state === "listening") this.stop()
          })
        )
        return stream
      })

    let token
    try {
      ;[token] = await Promise.all([this.token(), media])
      if (!current()) return
      this.resumeAudio()
      await this.context.audioWorklet.addModule(worklet())
    } catch (error) {
      // Whichever came first, the other is let go too.
      media.then(stopTracks, () => {})
      if (!current()) return
      this.abandon()
      if (error.name === "NotAllowedError" || error.name === "SecurityError") this.showError(deniedMessage())
      else if (error.name === "NotFoundError" || error.name === "OverconstrainedError") this.showError("no_microphone")
      else this.showError(error.message || "connection")
      return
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

    const channel = userSocket().channel(`dictation:${newId()}`, () => ({
      token,
      session: this.el.dataset.session || null,
    }))
    this.channel = channel
    channel.on("final", ({text}) => current() && this.finished(text))
    channel.on("error", ({reason}) => current() && this.failed(reason))
    // The server took all a dictation may hold and is transcribing it.
    channel.on("limit", () => current() && this.atLimit())
    // A dropped connection loses what the server held: the channel would
    // come back as a new dictation that has none of it.
    channel.onError(() => {
      if (current() && this.state !== "starting") this.failed("connection")
    })
    channel
      .join()
      .receive("ok", ({max_seconds}) => {
        if (!current()) return
        this.joined = true
        this.maxSeconds = max_seconds
        this.frames.slice(this.sent).forEach(f => this.send(f))
      })
      .receive("error", ({reason}) => current() && this.failed(reason))
      .receive("timeout", () => current() && this.failed("connection"))

    this.startedAt = performance.now()
    this.setState("listening")
    this.say("Listening")
    this.tick = window.setInterval(() => {
      if (this.time) this.time.textContent = clock((performance.now() - this.startedAt) / 1000)
    }, 250)
    this.later("audio", AUDIO_START_MS, () => {
      if (current() && this.state === "listening" && this.context && this.context.state !== "running")
        this.failed("audio_suspended")
    })
  },

  captured({samples, level: value, last}) {
    this.button.style.setProperty("--level", value.toFixed(3))
    if (samples.length > 0 && !this.stopSent) {
      const f = frame(this.frames.length, samples)
      this.frames.push(f)
      this.samples += samples.length
      if (this.joined) this.send(f)
    }
    // The length is counted in samples, which a slow or hidden tab cannot
    // make late.
    if (this.maxSeconds && this.samples >= (this.maxSeconds - 0.5) * RATE && this.state === "listening") this.stop()
    if (last) this.sendStop()
  },

  send(buffer) {
    this.channel.push("audio", buffer)
    this.sent++
  },

  stop() {
    if (this.state !== "listening") return
    window.clearInterval(this.tick)
    if (this.time) this.time.textContent = ""
    this.setState("transcribing")
    this.say("Transcribing")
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
    const push = () =>
      this.channel
        .push("stop", {last: this.frames.length - 1})
        .receive("error", ({reason}) => this.failed(reason || "frames_missing"))
        .receive("timeout", () => this.failed("connection"))
    if (this.joined) push()
    else this.channel.joinPush.receive("ok", push)
    this.waitForText()
  },

  // Whisper takes up to 30 s and a second for each second of audio; the
  // page waits a little longer than the server does.
  waitForText() {
    const seconds = this.samples / RATE
    this.later("final", 45000 + seconds * 1000, () => this.failed("timeout"))
  },

  finished(text) {
    const box = this.box()
    if (box && text) {
      const {start, end} = this.selectionNow(box)
      const {value, caret} = insertText(box.value, start, end, text)
      box.value = value
      box.setSelectionRange(caret, caret)
      box.dispatchEvent(new Event("input", {bubbles: true}))
    }
    const words = text ? text.trim().split(/\s+/).length : 0
    this.say(words === 0 ? "Nothing was heard" : words === 1 ? "Inserted 1 word" : `Inserted ${words} words`)
    this.abandon()
    this.setState("idle")
  },

  failed(reason) {
    if (this.attempt === null) return
    this.abandon()
    this.showError(reason)
  },

  cancel(said) {
    if (this.channel && this.joined) this.channel.push("cancel", {})
    this.abandon()
    this.setState("idle")
    if (said) this.say(said)
  },

  // Everything of this dictation goes, its audio first.
  abandon() {
    this.attempt = null
    this.clearTimers()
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
    stopTracks(this.stream)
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
