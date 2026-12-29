// Replies to one of Joseph's messages (Joseph.Replies on the server).
//
// The ReplyLine hook is on the line above the message box that says which
// message the next one replies to. It is on the page only while there is
// a reply, and while it is, Escape cancels the reply, as its × button
// does, when the focus is in the message form or nowhere in particular.
// An Escape that something else has taken (a dialog, the dictation, which
// throws its recording away first) is left to that. The server forgets the
// reply when the connection is lost, while the box keeps its text. So the
// line's key is kept here, and the box asks for the reply again once the
// page is back (restoreReply): the text never becomes an ordinary message
// by itself.
//
// followReply is the click on the quote at the top of a sent reply. The
// quote is a link to the message on the History page; when the message is
// on this page already, the page scrolls to it instead and marks it for a
// moment. The dashboard draws its conversation a page at a time, so the
// message may be one it has not loaded: the quote then asks the list it is
// in (`joseph:show-message`, which ScrollBottom in hooks.js takes) to load
// back to it, and only a list that cannot leaves the click to the link.

// Whether an Escape keydown cancels the reply. `active` is the element
// with the focus and `form` the message form.
export const cancelsReply = (event, active, form) => {
  if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return false
  if (event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return false
  if (!active || active.tagName === "BODY" || active.tagName === "HTML") return true
  return !!form && form.contains(active)
}

let lost = null
export const restoreReply = hook => {
  if (lost) hook.pushEvent("reply", {key: lost})
  lost = null
}

export const ReplyLine = {
  mounted() {
    this.keydown = event => {
      const cancel = document.getElementById(this.el.dataset.cancel)
      if (!cancel || !cancelsReply(event, document.activeElement, this.el.closest("form"))) return
      event.preventDefault()
      cancel.click()
    }
    window.addEventListener("keydown", this.keydown)
  },
  disconnected() {
    lost = this.el.dataset.key
  },
  destroyed() {
    window.removeEventListener("keydown", this.keydown)
  },
}

// Whether a click on a link should be left to the browser: another
// button, or a key held for a new tab or window.
const ownClick = event =>
  event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey ||
  event.shiftKey || event.altKey

// Scrolls to a message on the page and marks it for a moment.
export const reveal = target => {
  const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches
  target.scrollIntoView({block: "center", behavior: reduce ? "auto" : "smooth"})
  // The message takes the focus, so a screen reader goes on from there.
  if (!target.hasAttribute("tabindex")) target.setAttribute("tabindex", "-1")
  target.focus({preventScroll: true})
  target.dataset.replyFlash = "true"
  clearTimeout(target.replyFlash)
  target.replyFlash = setTimeout(() => delete target.dataset.replyFlash, 1600)
}

// The number of the message an element id names (`messages-412`), or null.
export const messageSeq = id => {
  const found = /^messages-(\d+)$/.exec(id || "")
  return found ? Number(found[1]) : null
}

export const followReply = event => {
  const link = event.target instanceof Element && event.target.closest("a[data-reply-to]")
  if (!link || ownClick(event)) return
  const id = link.dataset.replyTo
  const target = document.getElementById(id)
  if (target) {
    event.preventDefault()
    reveal(target)
    return
  }
  // Not on the page. A list that can load the message says so by
  // cancelling the event, and the link is then not followed.
  const seq = messageSeq(id)
  if (seq === null) return
  const ask = new CustomEvent("joseph:show-message", {
    bubbles: true,
    cancelable: true,
    detail: {id, seq, href: link.href},
  })
  // A link outside the list names it (`data-reply-list`): a row of the
  // "Needs you" list, which leads to its message.
  const from = document.getElementById(link.dataset.replyList) || link
  if (!from.dispatchEvent(ask)) event.preventDefault()
}
