// How a press on the microphone ends (the Dictation hook). It is pure, so
// assets/test/press.test.mjs tests it in node.
//
// `kind` is what ended it:
// - "up": the pointer was lifted (pointerup);
// - "cancel": the browser took the pointer away (pointercancel). Chrome on
//   Android seems to do this a few seconds into a hold, with the finger
//   still down, so it is not a release;
// - "lift": the finger left the screen (touchend) after a "cancel".
//
// `held` says whether the press has lasted longer than HOLD_MS, `state`
// is the hook's state, `mode` how the dictation was started ("pressed",
// "hold" or "tap", as in dictation_panel.js) and `startedByPress` whether
// this press started it.
//
// The answer is `{action, mode, waitForLift}`. `action` is "none", "stop",
// "stopWhenListening" (let go before the microphone opened) or "keep"
// (the recording goes on). `mode` is the mode from now on. `waitForLift`
// says that a later "lift" is to be taken as the release.
export function pressEnd({kind, held, state, mode, startedByPress}) {
  const recording = state === "listening" || state === "starting"
  if (!startedByPress || !recording) return {action: "none", mode, waitForLift: false}

  if (kind === "cancel") {
    // Keep recording, and say "Tap to stop": if no lift comes, a tap ends it.
    return {action: "keep", mode: "tap", waitForLift: true}
  }

  if (held) {
    return {action: state === "listening" ? "stop" : "stopWhenListening", mode: "hold", waitForLift: false}
  }

  // A short press is a tap: a second tap stops.
  return {action: "none", mode: mode === "pressed" || kind === "lift" ? "tap" : mode, waitForLift: false}
}
