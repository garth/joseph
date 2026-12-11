// What the recording panel says on a phone (the Dictation hook, and the
// panel in JosephWeb.ComposerComponents). It is pure, so
// assets/test/dictation_panel.test.mjs tests it in node.
//
// `state` is the hook's state. `mode` is how the dictation was started:
// "hold" once the press has lasted longer than HOLD_MS, "tap" once it
// ended sooner (or for a start from the keyboard), and "pressed" while a
// press that started it has not yet lasted that long. `heldBefore` says
// whether the user has ever dictated by holding, so that the tip about
// holding is shown until they have.
export function panelText({state, mode, heldBefore}) {
  switch (state) {
    case "starting":
      return {hint: "Starting the microphone…", tip: "", stop: mode !== "hold"}
    case "listening":
      if (mode === "hold") return {hint: "Release to stop", tip: "", stop: false}
      return {
        hint: "Tap to stop",
        tip: heldBefore ? "" : "Or hold the microphone while you speak, and let go to stop",
        stop: true,
      }
    case "transcribing":
      return {hint: "Transcribing…", tip: "", stop: false}
    default:
      return null
  }
}
