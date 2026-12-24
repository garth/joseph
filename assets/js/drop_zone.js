// Shows the drop zone's overlay (.attach-drop, see app.css) only while a
// drag of files is over it.
//
// LiveView's own phx-drop-target-active counts dragenter and dragleave
// events, and the count goes wrong when the drag leaves the window: the
// browsers differ in which events they send then, and Safari sends
// dragleave with no relatedTarget at all. The overlay then stayed up
// after the files had gone. So the overlay has a class of its own, which
// does not count anything:
//
//   * dragover, which fires all the time while a drag is over the page,
//     puts attach-drop-over on the zone under the drag (a child of the
//     zone counts), takes it off any other zone and restarts a timer;
//   * the class comes off when the timer runs out (no dragover for a
//     while means the drag is gone), when a dragleave has no relatedTarget
//     (the drag left the window), on drop and dragend, on Escape and when
//     the window loses focus.
//
// Only drags that carry files are looked at. The drop itself is still
// LiveView's.

export const CLASS = "attach-drop-over"
export const QUIET_MS = 500

const hasFiles = event => Array.from(event.dataTransfer?.types || []).includes("Files")

// `env` is for tests: `{window, document}`.
export function installDropZone(env = {}) {
  const win = env.window ?? globalThis.window
  const doc = env.document ?? globalThis.document
  let timer = null

  const clear = () => {
    clearTimeout(timer)
    timer = null
    for (const zone of doc.querySelectorAll(`.${CLASS}`)) zone.classList.remove(CLASS)
  }

  const over = event => {
    if (!hasFiles(event)) return
    const zone = event.target?.closest?.(".attach-drop")
    for (const other of doc.querySelectorAll(`.${CLASS}`)) if (other !== zone) other.classList.remove(CLASS)
    if (zone) zone.classList.add(CLASS)
    clearTimeout(timer)
    timer = setTimeout(clear, QUIET_MS)
  }

  const leave = event => { if (!event.relatedTarget) clear() }
  const escape = event => { if (event.key === "Escape") clear() }

  const listeners = [
    ["dragover", over],
    ["dragleave", leave],
    ["drop", clear],
    ["dragend", clear],
    ["keydown", escape],
  ]
  for (const [name, fn] of listeners) doc.addEventListener(name, fn, true)
  win.addEventListener("blur", clear)

  return () => {
    clear()
    for (const [name, fn] of listeners) doc.removeEventListener(name, fn, true)
    win.removeEventListener("blur", clear)
  }
}
