// The app's own confirmation dialog (JosephComponents.confirm_dialog/1, in
// the root layout), in place of the browser's confirm() box.
//
// A button that asks first carries data-confirm, as Phoenix has it:
//
//   data-confirm          the question, the dialog's title
//   data-confirm-detail   what doing it means, under the title (optional)
//   data-confirm-action   the label of the button that does it ("OK")
//   data-confirm-dismiss  the label of the button that does not ("Cancel")
//   data-confirm-tone     "danger" for something that destroys or stops
//                         something: the button is red, and the focus
//                         starts on the one that does nothing
//
// phoenix_html asks with window.confirm() on a "phoenix.link.click" event
// that it sends to the clicked element and each of its ancestors before it
// lets the click go on to LiveView. This takes that event first, on its way
// down at the window, so phoenix_html never hears of it, and cancels it,
// which makes phoenix_html stop the click. The dialog then opens. Cancel,
// Escape, a click on the dimmed page beside it, the Android app's Back
// button and a phone's back gesture close it and do nothing else. The
// confirm button closes it and clicks the element again, which this time
// is let through, so the click does just what the browser box's OK let it
// do: a phx-click is pushed, a submit button submits its form with its own
// name and value. Either way the focus goes back to the element.
//
// A button in the "Needs you" list carries a decision (phx-value-decision,
// Joseph.Needs.Decision), and the page can change it while the dialog is
// open. The answer is to what the dialog lists, so the click is let through
// with the decision that the button had then. If the list has moved on,
// the server refuses it and says what changed. If the button is gone,
// nothing is sent and a toast says so.
//
// While it is open, the keys are the dialog's: Tab goes round its buttons,
// and no key reaches the page's window bindings, such as the Escape that
// closes an overlay under it. Its clicks stop at the dialog too, so
// LiveView sees no click away from an overlay under it.

import {showToast} from "./toast.js"
import {layer} from "./viewers.js"

export const GONE = "Not sent: the row changed while you were deciding. Look at the list again."

const DECISION = "phx-value-decision"

// What the dialog says for `el`, from its data-confirm attributes.
export function confirmOptions(el) {
  const data = name => {
    const value = el.getAttribute(name)
    return value && value.trim() ? value.trim() : null
  }
  const tone = data("data-confirm-tone") === "danger" ? "danger" : "default"
  return {
    title: data("data-confirm") || "Are you sure?",
    detail: data("data-confirm-detail"),
    action: data("data-confirm-action") || "OK",
    dismiss: data("data-confirm-dismiss") || "Cancel",
    tone,
  }
}

// The index Tab (or Shift+Tab, `backwards`) moves the focus to among
// `count` stops, from the one at `index` (-1 when the focus is on none of
// them), going round.
export function trapStep(count, index, backwards) {
  if (count === 0) return -1
  if (index < 0) return backwards ? count - 1 : 0
  return (index + (backwards ? count - 1 : 1)) % count
}

// Wires up `dialog`, the root layout's #confirm-dialog. Answers a function
// that undoes it, for the tests.
export function installConfirmDialog(dialog, {win = window} = {}) {
  const part = name => dialog.querySelector(`[data-confirm-dialog-${name}]`)
  const title = part("title")
  const detail = part("detail")
  const confirm = part("confirm")
  const cancel = part("cancel")

  // The element the dialog is asking about while it is open, and the one
  // whose click is being let through.
  let opener = null
  let passing = null
  let decision = null
  let release = null

  const open = el => {
    const options = confirmOptions(el)
    opener = el
    decision = el.getAttribute(DECISION)
    title.textContent = options.title
    detail.textContent = options.detail || ""
    detail.hidden = !options.detail
    if (options.detail) dialog.setAttribute("aria-describedby", detail.id)
    else dialog.removeAttribute("aria-describedby")
    confirm.textContent = options.action
    cancel.textContent = options.dismiss
    dialog.dataset.tone = options.tone
    confirm.classList.toggle("glass-btn-destructive", options.tone === "danger")
    confirm.classList.toggle("glass-btn-primary", options.tone !== "danger")
    dialog.showModal()
    release = layer(() => finish(false))
    // Something that cannot be undone starts on the button that does
    // nothing, so a stray Enter does no harm.
    ;(options.tone === "danger" ? cancel : confirm).focus()
  }

  const finish = confirmed => {
    const el = opener
    if (!el) return
    opener = null
    release?.()
    release = null
    if (dialog.open) dialog.close()
    if (!el.isConnected) {
      if (confirmed && decision !== null) showToast(GONE)
      return
    }
    el.focus({preventScroll: true})
    if (!confirmed) return
    passing = el
    const now = el.getAttribute(DECISION)
    if (decision !== null) el.setAttribute(DECISION, decision)
    try {
      el.click()
    } finally {
      passing = null
      if (decision !== null && now !== null) el.setAttribute(DECISION, now)
    }
  }

  const onLinkClick = event => {
    const el = event.target
    if (!el || typeof el.hasAttribute !== "function" || !el.hasAttribute("data-confirm")) return
    // Neither this click nor the one let through goes on to window.confirm.
    event.stopPropagation()
    if (passing === el) return
    event.preventDefault()
    // A second click while the dialog is open (a double click) is dropped.
    if (!opener) open(el)
  }

  const onKey = event => {
    if (!dialog.open || !opener) return
    event.stopPropagation()
    if (event.key === "Escape") {
      event.preventDefault()
      finish(false)
    } else if (event.key === "Tab") {
      const stops = [...dialog.querySelectorAll("button:not([disabled])")]
      const next = stops[trapStep(stops.length, stops.indexOf(document.activeElement), event.shiftKey)]
      if (!next) return
      event.preventDefault()
      next.focus()
    }
  }

  const onClick = event => {
    event.stopPropagation()
    if (event.target.closest("[data-confirm-dialog-confirm]")) return finish(true)
    if (event.target.closest("[data-confirm-dialog-cancel]")) return finish(false)
    if (event.target === dialog) {
      // A click on the dimmed page lands on the dialog itself, outside its box.
      const box = dialog.getBoundingClientRect()
      const inside =
        event.clientX >= box.left && event.clientX <= box.right &&
        event.clientY >= box.top && event.clientY <= box.bottom
      if (!inside) finish(false)
    }
  }

  // The browser closes a modal dialog itself at times, as a phone's back
  // gesture may.
  const onClose = () => finish(false)

  // A new page, by a link or the server, takes the question with it.
  const onNavigate = event => {
    const kind = event.detail && event.detail.kind
    if (kind === "redirect" || kind === "initial") finish(false)
  }

  win.addEventListener("phoenix.link.click", onLinkClick, true)
  win.addEventListener("keydown", onKey, true)
  win.addEventListener("phx:page-loading-start", onNavigate)
  dialog.addEventListener("click", onClick)
  dialog.addEventListener("close", onClose)

  return () => {
    finish(false)
    win.removeEventListener("phoenix.link.click", onLinkClick, true)
    win.removeEventListener("keydown", onKey, true)
    win.removeEventListener("phx:page-loading-start", onNavigate)
    dialog.removeEventListener("click", onClick)
    dialog.removeEventListener("close", onClose)
  }
}
