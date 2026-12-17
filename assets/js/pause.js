// When a dictation the phone's assistant gesture started (assist.js) has
// heard all it is going to: the user spoke and then stopped for a while.
// Android tells an app nothing of the power button being let go, so a
// pause, or a tap on the panel, is what ends such a dictation.
//
// The Dictation hook feeds it each frame of audio as it comes, with the
// frame's level (0 to 1, as capture_worklet.js measures it) and its
// length in milliseconds. The time is counted in audio, not on the clock,
// so a slow page cannot make a pause out of a late frame. It is pure, and
// assets/test/pause.test.mjs tests it in node.
//
// Sound that never stops, such as talk nearby, would keep such a dictation
// open for ever, so it ends at longestMs whatever is heard. What it heard
// by then is not the user's own pause, so assist.js keeps those words in
// the box and sends nothing.

export const PAUSE = {
  // A frame at this level or above is speech. The worklet's level is the
  // frame's loudness times eight, so this is a little above the hiss the
  // phone's noise suppression leaves.
  speaking: 0.1,
  // Speech that must be heard before a pause may end the dictation, so a
  // click or a breath does not.
  speechMs: 300,
  // The quiet after speech that ends it.
  quietMs: 1500,
  // With no speech by then, nothing is going to be said.
  waitMs: 8000,
  // The longest such a dictation lasts.
  longestMs: 30_000,
}

// Answers an object whose feed(level, ms) says, for each frame, "pause"
// once the user has spoken and then been quiet for long enough,
// "nothing" once the wait for speech has run out, "limit" at the longest
// a dictation lasts, and null otherwise.
// After it has said either, it says nothing more.
export function pauseWatch(options = {}) {
  const limits = {...PAUSE, ...options}
  let time = 0
  let speech = 0
  let quiet = 0
  let done = false
  return {
    feed(level, ms) {
      if (done) return null
      time += ms
      if (time >= limits.longestMs) {
        done = true
        return "limit"
      }
      if (level >= limits.speaking) {
        speech += ms
        quiet = 0
        return null
      }
      quiet += ms
      if (speech >= limits.speechMs) {
        if (quiet < limits.quietMs) return null
        done = true
        return "pause"
      }
      if (time < limits.waitMs) return null
      done = true
      return "nothing"
    },
  }
}
