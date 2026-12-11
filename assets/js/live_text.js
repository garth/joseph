// Live text while the user dictates (the Dictation hook, and the
// `<id>-dictation-live` row in JosephWeb.ComposerComponents). The server
// sends what its live passes heard as `interim` messages: `stable`, the
// words two passes agreed on, which only grow, and `tentative`, the rest
// of the last pass. Live text is a preview and is never put in the box:
// the final text takes its place when the dictation stops.
//
// The functions here touch no browser API beyond what `render` is given,
// so assets/test/live_text.test.mjs tests them in node.

// The most the row shows, in characters: the end of what was said, which
// is what the user is looking for.
export const MAX_CHARS = 200

// Whether a message is to be shown: it is newer than the last one shown,
// and the dictation is still recording or being transcribed. A message
// that comes late or out of order is dropped.
export function accept(lastSeq, state, {seq}) {
  return Number.isInteger(seq) && seq > lastSeq && (state === "listening" || state === "transcribing")
}

// The end of the text, cut at a word, so that the row stays a line or two:
// {stable, tentative, cut}.
export function tail({stable = "", tentative = ""}, max = MAX_CHARS) {
  stable = stable.trim()
  tentative = tentative.trim()
  const length = stable.length + (stable && tentative ? 1 : 0) + tentative.length
  if (length <= max) return {stable, tentative, cut: false}
  let drop = length - max
  // Cut the settled words first; the tentative ones are the newest.
  if (drop <= stable.length) {
    stable = cutStart(stable, drop)
    return {stable, tentative, cut: true}
  }
  drop -= stable.length + (stable ? 1 : 0)
  return {stable: "", tentative: cutStart(tentative, drop), cut: true}
}

// Drops `count` characters from the start, and the rest of a word cut in two.
function cutStart(text, count) {
  const rest = text.slice(count)
  if (count === 0 || text[count - 1] === " ") return rest.trimStart()
  const space = rest.indexOf(" ")
  return space === -1 ? "" : rest.slice(space + 1).trimStart()
}

// Fills the row: `el` holds `[data-live-stable]`, `[data-live-tentative]`
// and `[data-live-cut]`. Empty text hides it.
export function render(el, text) {
  if (!el) return
  const {stable, tentative, cut} = tail(text || {})
  el.querySelector("[data-live-cut]").hidden = !cut
  el.querySelector("[data-live-stable]").textContent = stable
  el.querySelector("[data-live-tentative]").textContent = stable && tentative ? " " + tentative : tentative
  el.hidden = !stable && !tentative
}

export function clear(el) {
  if (!el) return
  render(el, {})
}
