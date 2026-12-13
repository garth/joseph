// Shows a Markdown document from a task's files area over the page, in the
// app's own theme (the markdown_viewer component).
//
// A link to a document (a.file-markdown) is a link to the file itself. A
// plain click or Enter on one opens the dialog here; a click with Ctrl,
// Cmd, Shift or Alt, or with the middle button, is left to the browser,
// which opens the file as it is in a new tab. The links come and go with
// the messages, so the click is caught on the document.
//
// The document comes rendered from /documents/<session id>/<path>, as JSON,
// and its HTML goes into the article. The server makes that HTML from a
// fixed set of elements with no attributes taken from the text, so it can
// go in as it is. A link in it to another document opens that one in its
// place; a link to one of its own headings (a.doc-anchor) moves there
// without changing the page's address; a picture opens in the image
// viewer, over this one.
//
// As with the image viewer, the dialog is a native modal one in an element
// with phx-update="ignore". It closes by its button, by Escape, by a click
// on the dimmed page beside it, by the browser (a phone's back gesture)
// and by the Android app's Back button (viewers.js), and the focus goes
// back to the link that opened it. The browser history is left alone, as
// the image viewer leaves it. Escape is taken before LiveView hears of
// it, and while the image viewer is open over this one the keys are that
// viewer's.

import {viewers} from "./viewers.js"

const DOCUMENT_LINKS = "a.file-markdown"

// A part of an address, decoded, or as it stands when it cannot be: a
// browser keeps a % that begins no escape (100%.md), and
// decodeURIComponent throws on it.
export function safeDecode(text) {
  try {
    return decodeURIComponent(text)
  } catch (_error) {
    return text
  }
}

// The address the rendered document comes from, for the address of the
// file (`/files/<session id>/<path>`), or null for anything else.
export function documentAddress(href, base) {
  let url
  try {
    url = new URL(href, base)
  } catch (_error) {
    return null
  }
  if (base && url.origin !== new URL(base).origin) return null
  const match = url.pathname.match(/^\/files\/([^/]+)\/(.+)$/)
  if (!match || !/\.(md|markdown)$/i.test(match[2])) return null
  return {
    address: `/documents/${match[1]}/${match[2]}`,
    anchor: url.hash.length > 1 ? safeDecode(url.hash.slice(1)) : null,
  }
}

// A size in bytes, in words.
export function sizeLabel(bytes) {
  if (!Number.isFinite(bytes) || bytes < 0) return ""
  if (bytes < 1024) return `${bytes} bytes`
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

// What to say when the document cannot be shown, for the answer's status
// and body (null when there was no answer that could be read).
export function failureMessage(status, body) {
  const error = body && body.error
  if (status === 413 || error === "too_large") {
    const size = sizeLabel(body && body.size)
    const limit = sizeLabel(body && body.limit)
    return `This document is too large to show here${size ? ` (${size}` : ""}${
      size && limit ? `; the limit is ${limit})` : size ? ")" : ""
    }. Open it as it is or download it.`
  }
  if (status === 422 || error === "not_text") {
    return "This file is not text that can be shown here. Open it as it is or download it."
  }
  if (status === 404 || error === "not_found") {
    return "This document is not there any more. The task's files may have been deleted."
  }
  return "The document could not be loaded. Try again, or open it as it is."
}

// The focusable controls of the dialog, in order, for the Tab trap.
const FOCUSABLE = "a[href], button:not([disabled]), [tabindex]:not([tabindex='-1'])"

// Bits of Node.compareDocumentPosition.
const PRECEDING = 2
const FOLLOWING = 4

// Where Tab, or Shift+Tab with `backwards`, takes the focus from `active`,
// going round `stops`, the dialog's controls in document order. The focus
// may be on something that is not a stop, such as a heading the viewer
// moved to: Tab then goes to the first stop after it in the document, and
// past the last one back to the first.
export function nextStop(stops, active, backwards) {
  if (stops.length === 0) return null
  const at = stops.indexOf(active)
  if (at !== -1) return stops[(at + (backwards ? stops.length - 1 : 1)) % stops.length]
  if (active && typeof active.compareDocumentPosition === "function") {
    if (backwards) {
      const before = stops.filter(stop => active.compareDocumentPosition(stop) & PRECEDING)
      return before.length > 0 ? before[before.length - 1] : stops[stops.length - 1]
    }
    return stops.find(stop => active.compareDocumentPosition(stop) & FOLLOWING) || stops[0]
  }
  return backwards ? stops[stops.length - 1] : stops[0]
}

export const MarkdownViewer = {
  mounted() {
    const dialog = this.el.querySelector("dialog")
    const part = name => dialog.querySelector(`[data-markdown-viewer-${name}]`)
    const title = part("title")
    const name = part("name")
    const raw = part("raw")
    const download = part("download")
    const scroll = part("scroll")
    const status = part("status")
    const body = part("body")
    this.dialog = dialog
    this.request = null

    const reset = () => {
      if (this.request) this.request.abort()
      this.request = null
      body.replaceChildren()
      status.textContent = ""
      dialog.removeAttribute("aria-busy")
    }

    const goTo = anchor => {
      const heading = anchor && body.querySelector(`[id="${CSS.escape(anchor)}"]`)
      if (!heading) return false
      heading.setAttribute("tabindex", "-1")
      heading.scrollIntoView({block: "start"})
      heading.focus({preventScroll: true})
      return true
    }

    // A document that cannot be shown here is still offered as it is,
    // under the words that say why.
    const fail = (message, offer) => {
      body.replaceChildren()
      status.textContent = message
      if (!offer) return
      const row = document.createElement("p")
      row.className = "markdown-viewer-offer"
      for (const [control, words] of [[raw, "Open it as it is"], [download, "Download it"]]) {
        const link = control.cloneNode(false)
        for (const name of ["id", "title", "data-markdown-viewer-raw", "data-markdown-viewer-download"]) {
          link.removeAttribute(name)
        }
        link.className = "glass-btn"
        link.textContent = words
        row.append(link)
      }
      body.append(row)
    }

    const load = async (link, target) => {
      reset()
      const fileName = safeDecode(link.pathname.split("/").pop() || "")
      title.textContent = fileName || "Document"
      name.hidden = true
      raw.href = link.pathname
      download.href = `${link.pathname}?download=1`
      status.textContent = "Loading the document…"
      dialog.setAttribute("aria-busy", "true")
      scroll.scrollTop = 0

      const request = new AbortController()
      this.request = request
      let response, answer
      try {
        response = await fetch(target.address, {credentials: "same-origin", signal: request.signal})
        answer = await response.json().catch(() => null)
      } catch (_error) {
        if (request.signal.aborted) return
        response = null
      }
      if (this.request !== request) return
      this.request = null
      dialog.removeAttribute("aria-busy")

      if (!response || !response.ok || !answer || typeof answer.html !== "string") {
        const gone = response && response.status === 404
        fail(failureMessage(response && response.status, answer), !gone)
        return
      }

      title.textContent = answer.title || answer.name || fileName
      name.textContent = answer.name || ""
      name.hidden = !answer.title || answer.title === answer.name
      if (answer.raw) raw.href = answer.raw
      if (answer.download) download.href = answer.download
      status.textContent = ""
      body.innerHTML = answer.html
      if (!goTo(target.anchor)) scroll.scrollTop = 0
    }

    this.open = event => {
      if (event.defaultPrevented || event.button !== 0) return
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return
      const link = event.target.closest && event.target.closest(DOCUMENT_LINKS)
      if (!link) return
      const target = documentAddress(link.href, window.location.href)
      // A browser without modal dialogs follows the link.
      if (!target || typeof dialog.showModal !== "function") return
      event.preventDefault()

      if (!dialog.open) {
        this.opener = link
        dialog.showModal()
        viewers.opened(this.viewer)
      }
      // A link in the document is about to go with it.
      scroll.focus({preventScroll: true})
      load(link, target)
    }
    document.addEventListener("click", this.open)

    // A tap does not always give a link the focus, so the browser's own
    // return of the focus is not relied on.
    const closed = () => {
      const opener = this.opener
      this.opener = null
      viewers.closed(this.viewer)
      reset()
      if (opener && opener.isConnected) opener.focus({preventScroll: true})
    }
    const close = () => {
      dialog.close()
      closed()
    }
    this.viewer = {close}

    // The image viewer may be open over this one, from a picture in the
    // document; then the keys are its own.
    const covered = () => !!document.querySelector("dialog.image-viewer[open]")

    this.keys = event => {
      // The image viewer takes its own keys first or here, in whichever
      // order the two hooks were mounted.
      if (event.defaultPrevented || !dialog.open || covered()) return
      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        close()
      } else if (event.key === "Tab") {
        // The browser lets Tab leave a modal dialog for its own toolbar.
        // Here it goes round the dialog's controls and the document's
        // links, from wherever the focus is: a heading the viewer moved to
        // is not a stop itself, and may come after the last one.
        const stops = [...dialog.querySelectorAll(FOCUSABLE)].filter(
          element => !element.closest("[hidden]") && element.getClientRects().length > 0,
        )
        const active = dialog.contains(document.activeElement) ? document.activeElement : null
        const next = nextStop(stops, active, event.shiftKey)
        if (!next) return
        event.preventDefault()
        next.focus()
      }
    }
    window.addEventListener("keydown", this.keys, true)

    dialog.addEventListener("click", event => {
      if (event.target === dialog) {
        // A click on the dimmed page beside the sheet lands on the dialog
        // itself, outside its box.
        const box = dialog.getBoundingClientRect()
        const inside =
          event.clientX >= box.left && event.clientX <= box.right &&
          event.clientY >= box.top && event.clientY <= box.bottom
        if (!inside) close()
        return
      }
      if (event.target.closest("[data-markdown-viewer-close]")) {
        close()
        return
      }
      const anchor = event.target.closest("a.doc-anchor")
      if (anchor) {
        event.preventDefault()
        goTo(safeDecode(anchor.hash.slice(1)))
      }
    })

    // The browser closes the dialog itself at times, as a phone's back
    // gesture may, and says so a moment after.
    dialog.addEventListener("close", () => {
      if (!dialog.open) closed()
    })
  },
  destroyed() {
    document.removeEventListener("click", this.open)
    window.removeEventListener("keydown", this.keys, true)
    if (this.request) this.request.abort()
    if (this.dialog.open) this.dialog.close()
    viewers.closed(this.viewer)
  },
}
