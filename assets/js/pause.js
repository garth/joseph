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

// A fixed level for speech was not enough. On the Pixel a dictation in a
// quiet room ran 14.2 s before it stopped, because every frame of the
// room's noise that reached the level started the quiet over, and such
// frames, here and there, added up to speech that nobody spoke. So the
// watch learns the room's level as it goes (the floor) and counts as
// speech only sound well above it that lasts: a single loud frame neither
// counts as speech nor breaks a pause.

export const PAUSE = {
  // The least a frame's level must be to be speech. The worklet's level is
  // the frame's loudness times eight, so this is a little above the hiss
  // the phone's noise suppression leaves.
  speaking: 0.1,
  // And it must be this many times the room's level.
  aboveRoom: 3,
  // How long a run of loud frames must last to be speech. A shorter one,
  // a click or a knock, is part of the quiet.
  runMs: 200,
  // Speech that must be heard before a pause may end the dictation, so a
  // cough does not.
  speechMs: 300,
  // The quiet after speech that ends it.
  quietMs: 1500,
  // With no speech by then, nothing is going to be said.
  waitMs: 8000,
  // The longest such a dictation lasts.
  longestMs: 30_000,
  // How slowly the room's level follows a rise (it follows a fall at
  // once), so that speech does not become the room.
  riseMs: 1000,
  // Speech at this level or above is clear: someone spoke to the phone.
  // Words heard with less of it than clearMs may be Whisper's own, which
  // it makes up from noise ("Thank you.", "I have a question."), so
  // assist.js does not send them by itself (heard().faint).
  clear: 0.3,
  clearMs: 400,
}

// Answers an object whose feed(level, ms) says, for each frame, "pause"
// once the user has spoken and then been quiet for long enough,
// "nothing" once the wait for speech has run out, "limit" at the longest
// a dictation lasts, and null otherwise. After it has said one of them it
// says nothing more. Its heard() says what it heard: speechMs, the length
// of the speech, clearMs, how much of it was clear, faint, whether that
// was too little, and the room's level (floor) and the loudest frame
// (peak), which the Dictation hook puts in its trace.
export function pauseWatch(options = {}) {
  const limits = {...PAUSE, ...options}
  let time = 0
  let speech = 0
  let clear = 0
  let quiet = 0
  let peak = 0
  // The room's level: the first frame's, and then it falls at once to a
  // quieter frame and rises slowly to a louder one that is not speech.
  let floor = null
  // Loud frames not yet long enough to be speech, and whether the loud
  // frames now are part of speech already heard.
  let run = {ms: 0, clearMs: 0}
  let speaking = false
  let done = false

  const end = said => {
    done = true
    return said
  }

  return {
    feed(level, ms) {
      if (done) return null
      time += ms
      peak = Math.max(peak, level)
      if (time >= limits.longestMs) return end("limit")
      const loud = level >= Math.max(limits.speaking, (floor ?? 0) * limits.aboveRoom)
      if (floor === null || level < floor) floor = level
      if (loud) {
        run.ms += ms
        if (level >= limits.clear) run.clearMs += ms
        if (speaking || run.ms >= limits.runMs) {
          speaking = true
          speech += run.ms
          clear += run.clearMs
          run = {ms: 0, clearMs: 0}
          quiet = 0
          return null
        }
      } else {
        speaking = false
        run = {ms: 0, clearMs: 0}
        floor += (level - floor) * (1 - Math.exp(-ms / limits.riseMs))
      }
      quiet += ms
      if (speech >= limits.speechMs) return quiet < limits.quietMs ? null : end("pause")
      return time < limits.waitMs ? null : end("nothing")
    },
    heard() {
      return {
        speechMs: speech,
        clearMs: clear,
        faint: clear < limits.clearMs,
        floor: floor ?? 0,
        peak,
      }
    },
  }
}
