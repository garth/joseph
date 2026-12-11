// The microphone button in the message box (JosephWeb.ComposerComponents).
// The audio goes to the server over the "dictation:<id>" channel as 16 kHz
// PCM frames, and the text comes back and goes into the box. The audio is
// kept only in this page's memory and the server's, and only until the
// text arrives.
//
// A tap starts dictation and a second tap stops it. Holding the button
// for longer than HOLD_MS is push-to-talk: letting go stops it. Escape
// throws the dictation away.

import {userSocket} from "./user_socket.js"
import {frame, insertText, clock} from "./pcm.js"
import {WORKLET} from "./capture_worklet.js"
import {inApp} from "./android.js"

const HOLD_MS = 300

let workletUrl = null
const worklet = () =>
  (workletUrl ||= URL.createObjectURL(new Blob([WORKLET], {type: "application/javascript"})))

const newId = () =>
  window.crypto && crypto.randomUUID
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`

const MESSAGES = {
  busy: "Another dictation is open on this device.",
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
  connection: "The server could not be reached.",
}

function deniedMessage() {
  if (inApp()) return "Joseph may not use the microphone. Allow it in the phone's settings, under Apps, Joseph, Permissions."
  if (/iPhone|iPad/.test(navigator.userAgent))
    return "The microphone was not allowed. Allow it when asked: iOS asks again each time the app opens."
  return "The microphone was not allowed. Allow it for this site in the browser's site settings."
}

export const Dictation = {
  mounted() {
    this.button = this.el.querySelector("[data-dictation-button]")
    this.status = this.el.querySelector("[data-dictation-status]")
    this.time = this.el.querySelector("[data-dictation-time]")
    this.message = document.getElementById(this.el.dataset.message)
    this.state = "idle"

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
      const held = this.pressedAt && performance.now() - this.pressedAt > HOLD_MS
      this.pressedAt = null
      if (held && this.startedByPress && this.state === "listening") this.stop()
    })
    this.button.addEventListener("click", () => {
      if (this.startedByPress) {
        this.startedByPress = false
        return
      }
      if (this.state === "listening") this.stop()
      else if (this.state === "starting") this.cancel()
      else if (this.state === "idle" || this.state === "error") this.start()
    })
    this.escape = event => {
      if (event.key !== "Escape") return
      if (this.state === "listening" || this.state === "starting") {
        event.preventDefault()
        this.cancel()
        this.say("Dictation cancelled")
      }
    }
    document.addEventListener("keydown", this.escape)
  },

  destroyed() {
    document.removeEventListener("keydown", this.escape)
    this.release()
    if (this.channel) this.channel.leave()
  },

  box() {
    return document.getElementById(this.el.dataset.box)
  },

  setState(state) {
    this.state = state
    this.el.dataset.state = state
    const listening = state === "listening" || state === "starting"
    this.button.setAttribute("aria-pressed", listening ? "true" : "false")
    const label = listening ? "Stop dictating" : state === "transcribing" ? "Transcribing" : "Dictate"
    this.button.setAttribute("aria-label", label)
    this.button.title = listening ? "Stop dictating (Escape throws it away)" : label === "Dictate" ? "Dictate: tap, or hold to talk" : label
  },

  say(text) {
    // Cleared first, so the same words are read out again.
    this.status.textContent = ""
    window.setTimeout(() => (this.status.textContent = text), 50)
  },

  showError(reason) {
    const text = MESSAGES[reason] || reason
    this.setState("error")
    this.say(text)
    if (this.message) {
      this.message.textContent = text
      this.message.hidden = false
      window.clearTimeout(this.messageTimer)
      this.messageTimer = window.setTimeout(() => (this.message.hidden = true), 6000)
    }
  },

  hideError() {
    if (this.message) this.message.hidden = true
  },

  token() {
    return new Promise((resolve, reject) => {
      this.pushEvent("dictation_token", {}, reply => {
        if (reply && reply.token) resolve(reply.token)
        else reject(new Error((reply && reply.error) || "unauthorised"))
      })
    })
  },

  async start() {
    this.hideError()
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || !window.AudioWorkletNode) {
      this.showError("insecure")
      return
    }
    this.setState("starting")
    this.frames = []
    this.sent = 0
    this.joined = false
    this.flushed = false
    this.cancelled = false
    this.selection = this.selectionOf(this.box())

    // iOS only lets the audio start inside the press itself.
    try {
      this.context = new AudioContext()
      this.context.resume()
    } catch (_error) {
      this.showError("insecure")
      return
    }

    let token
    try {
      ;[token, this.stream] = await Promise.all([
        this.token(),
        navigator.mediaDevices.getUserMedia({
          audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1},
        }),
      ])
      await this.context.audioWorklet.addModule(worklet())
    } catch (error) {
      this.release()
      if (this.cancelled) return
      if (error.name === "NotAllowedError" || error.name === "SecurityError") this.showError(deniedMessage())
      else if (error.name === "NotFoundError" || error.name === "OverconstrainedError") this.showError("no_microphone")
      else this.showError(error.message || "connection")
      return
    }
    if (this.cancelled) return this.release()

    this.node = new AudioWorkletNode(this.context, "joseph-capture", {
      numberOfOutputs: 1,
      processorOptions: {sampleRate: this.context.sampleRate},
    })
    this.node.port.onmessage = ({data}) => this.captured(data)
    this.source = this.context.createMediaStreamSource(this.stream)
    this.source.connect(this.node)
    // A node that leads nowhere may not be run; this one writes silence.
    this.node.connect(this.context.destination)

    this.channel = userSocket().channel(`dictation:${newId()}`, () => ({
      token,
      session: this.el.dataset.session || null,
    }))
    this.channel.on("final", ({text}) => this.finished(text))
    this.channel.on("error", ({reason}) => this.failed(reason))
    this.channel
      .join()
      .receive("ok", ({max_seconds}) => {
        this.joined = true
        this.maxSeconds = max_seconds
        this.frames.slice(this.sent).forEach(f => this.send(f))
      })
      .receive("error", ({reason}) => this.failed(reason))
      .receive("timeout", () => this.failed("connection"))

    this.startedAt = performance.now()
    this.setState("listening")
    this.say("Listening")
    this.tick = window.setInterval(() => {
      const seconds = (performance.now() - this.startedAt) / 1000
      if (this.time) this.time.textContent = clock(seconds)
      if (this.maxSeconds && seconds >= this.maxSeconds - 1) this.stop()
    }, 250)
  },

  captured({samples, level: value, last}) {
    this.button.style.setProperty("--level", value.toFixed(3))
    if (samples.length > 0) {
      const f = frame(this.frames.length, samples)
      this.frames.push(f)
      if (this.joined) this.send(f)
    }
    if (last) {
      this.flushed = true
      this.sendStop()
    }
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
    if (this.node) this.node.port.postMessage("flush")
    else this.sendStop()
  },

  sendStop() {
    this.releaseMicrophone()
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
    this.done()
    this.setState("idle")
  },

  failed(reason) {
    if (this.state === "idle") return
    this.done()
    this.showError(reason)
  },

  cancel() {
    this.cancelled = true
    window.clearInterval(this.tick)
    if (this.channel && this.joined) this.channel.push("cancel", {})
    this.done()
    this.setState("idle")
  },

  // Everything of this dictation goes, its audio first.
  done() {
    window.clearInterval(this.tick)
    this.release()
    this.frames = []
    if (this.channel) {
      this.channel.leave()
      this.channel = null
    }
    if (this.time) this.time.textContent = ""
    this.button.style.removeProperty("--level")
  },

  releaseMicrophone() {
    if (this.stream) this.stream.getTracks().forEach(track => track.stop())
    this.stream = null
    if (this.source) this.source.disconnect()
    this.source = null
  },

  release() {
    this.releaseMicrophone()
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
