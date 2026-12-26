// Keeps the microphone's stream for a short while after a dictation, so
// the next one in the same page does not ask for permission again.
//
// WebKit asks again for a getUserMedia call that comes more than about a
// minute after the last capture ended (bug 215884, comment 15), and a
// Home Screen web app asks once for each launch and nothing the page does
// changes that (bug 327237). Within a launch, a stream
// that is still live counts as capture going on, which the browser does
// not ask about again. So the stream is held with its tracks switched off
// (`enabled = false`: they carry silence and nothing is recorded) and
// stopped for good after `ms` with no use, when the page is hidden, or
// when the browser ends it.
//
// Joseph's Android app is not to hold it (`ms: 0`): the app grants the
// microphone itself, so nothing is asked, and Android is in call mode for as
// long as the WebView has a microphone open. The volume keys then change the
// call volume, whatever is being heard.
//
// It is pure apart from the timer functions it is given, so that the tests
// can run it without a browser.

// How long an unused stream is kept. Under a minute would not stop the
// prompts, and every minute more is a minute the phone may show its
// microphone indicator.
export const HOLD_MS = 3 * 60 * 1000

// A stream can be used again only while all its audio tracks are live and
// not muted by the system (a phone mutes them when the page goes away).
export function usable(stream) {
  if (!stream || typeof stream.getAudioTracks !== "function") return false
  const tracks = stream.getAudioTracks()
  return tracks.length > 0 && tracks.every(track => track.readyState === "live" && !track.muted)
}

function stop(stream) {
  stream.getTracks().forEach(track => track.stop())
}

// How many streams are held now, whoever holds them.
let holding = 0

// Whether the page holds a microphone's stream. server_voice.js leaves the
// phone's sound settings alone meanwhile.
export const micHeld = () => holding > 0

export function createHold({ms = HOLD_MS, setTimer = setTimeout, clearTimer = clearTimeout} = {}) {
  let held = null
  let timer = null

  const drop = () => {
    clearTimer(timer)
    timer = null
    const stream = held
    held = null
    if (!stream) return
    holding -= 1
    stop(stream)
  }

  return {
    // The held stream, switched on again, or null.
    take() {
      clearTimer(timer)
      timer = null
      const stream = held
      held = null
      if (!stream) return null
      holding -= 1
      if (!usable(stream)) {
        stop(stream)
        return null
      }
      stream.getAudioTracks().forEach(track => (track.enabled = true))
      return stream
    },

    // Switches the stream off and keeps it, or stops it when it cannot be
    // used again or is not to be held. A stream held already is stopped in
    // favour of this one.
    keep(stream) {
      if (!stream) return
      drop()
      if (ms <= 0 || !usable(stream)) {
        stop(stream)
        return
      }
      stream.getAudioTracks().forEach(track => {
        track.enabled = false
        track.addEventListener("ended", () => held === stream && drop(), {once: true})
      })
      held = stream
      holding += 1
      timer = setTimer(drop, ms)
    },

    drop,
    holding: () => held !== null,
  }
}
