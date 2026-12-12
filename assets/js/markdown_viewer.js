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
// on the dimmed page beside it and by the browser (a phone's back gesture),
// and the focus goes back to the link that opened it. The browser history
// is left alone, as the image viewer leaves it. Escape is taken before
// LiveView hears of it, and while the image viewer is open over this one
// the keys are that viewer's.

const DOCUMENT_LINKS = "a.file-markdown"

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
    anchor: url.hash.length > 1 ? decodeURIComponent(url.hash.slice(1)) : null,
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
      const fileName = decodeURIComponent(link.pathname.split("/").pop() || "")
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
      reset()
      if (opener && opener.isConnected) opener.focus({preventScroll: true})
    }
    const close = () => {
      dialog.close()
      closed()
    }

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
        // Here it goes round the dialog's controls and the document's links.
        const stops = [...dialog.querySelectorAll(FOCUSABLE)].filter(
          element => !element.closest("[hidden]") && element.getClientRects().length > 0,
        )
        if (stops.length === 0) return
        const edge = event.shiftKey ? stops[0] : stops[stops.length - 1]
        if (document.activeElement !== edge && dialog.contains(document.activeElement)) return
        event.preventDefault()
        stops[event.shiftKey ? stops.length - 1 : 0].focus()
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
        goTo(decodeURIComponent(anchor.hash.slice(1)))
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
  },
}
