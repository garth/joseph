// What the recording panel says on a phone (the Dictation hook, and the
// panel in JosephWeb.ComposerComponents). It is pure, so
// assets/test/dictation_panel.test.mjs tests it in node.
//
// `state` is the hook's state. `mode` is how the dictation was started:
// "hold" once the press has lasted longer than HOLD_MS, "tap" once it
// ended sooner (or for a start from the keyboard), "pressed" while a
// press that started it has not yet lasted that long, and "assist" for one
// the phone's assistant gesture started. `heldBefore` says
// whether the user has ever dictated by holding, so that the tip about
// holding is shown until they have. `waiting` says that the connection is
// away and the recording waits for it: while it records the panel says so,
// and once it has stopped the panel makes way for the page's message, which
// has the buttons to try again or to discard it.
const WAITING = "No connection: what you say is kept and sent when it is back"

export function panelText({state, mode, heldBefore, waiting = false}) {
  switch (state) {
    case "starting":
      return {hint: "Starting the microphone…", tip: "", stop: mode !== "hold"}
    case "listening":
      if (mode === "hold") return {hint: "Release to stop", tip: waiting ? WAITING : "", stop: false}
      if (waiting) return {hint: mode === "assist" ? "Listening" : "Tap to stop", tip: WAITING, stop: true}
      // The phone's assistant gesture (assist.js): a pause ends it.
      if (mode === "assist") return {hint: "Listening", tip: "Pause when you have finished, or tap to stop", stop: true}
      return {
        hint: "Tap to stop",
        tip: heldBefore ? "" : "Or hold the microphone while you speak, and let go to stop",
        stop: true,
      }
    case "transcribing":
      return waiting ? null : {hint: "Transcribing…", tip: "", stop: false}
    default:
      return null
  }
}
