// The box in a row of the "Needs you" list, for a reply in the reader's
// own words.
//
// Enter sends and Shift+Enter makes a new line, as in the message box. On a
// touch screen Enter makes the new line, and the button sends.
//
// What is typed is kept in the tab's session storage under the form's id,
// so folding the row, turning the page of tasks or loading the page again
// loses nothing. The key kept with it goes with every try at sending the
// same words, so that the server takes them once. The server says when it
// has them (needs:sent), and the box is emptied then and not before.
//
// A row that leaves the list takes its box along. The server names the boxes
// there are, as the page connects and whenever they change (needs:forms), and
// words that wait in any other go to the message box, after what is in it.

import {showToast} from "./toast.js"

const PREFIX = "joseph:row-reply:"
export const MOVED = "That row has closed. What you had typed in it is in the message box."

const touch = window.matchMedia("(pointer: coarse)")

const newKey = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, "0")).join("")

// Storage may be full or switched off, so what is typed is kept here too,
// for as long as the page is open.
const drafts = new Map()

const parse = json => {
  try {
    const draft = JSON.parse(json)
    if (typeof draft?.text === "string" && typeof draft?.key === "string") return draft
  } catch (_error) {}
  return null
}

function kept(id) {
  if (drafts.has(id)) return drafts.get(id)
  try {
    return parse(sessionStorage.getItem(PREFIX + id))
  } catch (_error) {
    return null
  }
}

function keptIds() {
  const ids = new Set(drafts.keys())
  try {
    for (const name of Object.keys(sessionStorage)) if (name.startsWith(PREFIX)) ids.add(name.slice(PREFIX.length))
  } catch (_error) {}
  return ids
}

function keep(id, draft) {
  if (draft) drafts.set(id, draft)
  else drafts.delete(id)
  try {
    if (draft) sessionStorage.setItem(PREFIX + id, JSON.stringify(draft))
    else sessionStorage.removeItem(PREFIX + id)
  } catch (_error) {}
}

function moveToMessageBox(text) {
  const box = document.getElementById("message-body")
  if (!box) return false
  box.value = box.value.trim() === "" ? text : `${box.value.trimEnd()}\n\n${text}`
  box.dispatchEvent(new Event("input", {bubbles: true}))
  return true
}

export function installRowReplies() {
  window.addEventListener("phx:needs:sent", ({detail}) => {
    keep(detail.form, null)
    const box = document.getElementById(`${detail.form}-body`)
    if (box) {
      box.value = ""
      box.style.height = ""
    }
  })
  window.addEventListener("phx:needs:forms", ({detail}) => {
    for (const id of keptIds()) {
      if (detail.forms.includes(id)) continue
      const draft = kept(id)
      const written = draft && draft.text.trim() !== ""
      if (written && !moveToMessageBox(draft.text)) continue
      keep(id, null)
      if (written) showToast(MOVED)
    }
  })
}

export const RowReply = {
  mounted() {
    this.box = this.el.querySelector("textarea")
    this.key = this.el.querySelector("[data-message-key]")
    const draft = kept(this.el.id)
    if (draft) this.box.value = draft.text
    this.grow()

    this.box.addEventListener("input", () => {
      const text = this.box.value
      // Other words are another message.
      keep(this.el.id, text === "" ? null : {text, key: newKey()})
      this.grow()
    })
    this.box.addEventListener("keydown", event => {
      // Enter that ends an input method's composition is not a send.
      if (event.key !== "Enter" || event.isComposing || event.keyCode === 229) return
      const chord = event.ctrlKey || event.metaKey
      if (!chord && (event.shiftKey || event.altKey || touch.matches)) return
      event.preventDefault()
      this.el.requestSubmit()
    })
    // Before LiveView hears of it: white space alone is not sent.
    this.el.addEventListener(
      "submit",
      event => {
        const text = this.box.value
        if (text.trim() === "") {
          event.preventDefault()
          event.stopImmediatePropagation()
          this.box.focus()
          return
        }
        const draft = kept(this.el.id)
        const key = draft?.text === text ? draft.key : newKey()
        keep(this.el.id, {text, key})
        this.key.value = key
      },
      true,
    )
  },
  grow() {
    this.box.style.height = ""
    if (this.box.value !== "") this.box.style.height = `${this.box.scrollHeight}px`
  },
}
