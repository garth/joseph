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
// has the words with that key (needs:sent), and the box is emptied of them
// then and not before.
//
// The words also keep the decision they were begun on, from the form's
// data-decision (Joseph.Needs.Decision), and are sent with that one. A row
// can come to ask something else while its reader types, and the server
// then refuses the reply and says what changed (needs:refused). From there
// on the words belong to what the reader was told.
//
// A row that leaves the list takes its box along. The server names the boxes
// there are, as the page connects and whenever they change (needs:forms).
// The page asks it which of the kept words it has already, since a
// connection can drop between a reply and the word that it was taken, and
// lets those go. What waits in a box that is gone moves to the message box,
// after what is in it, under a line that says what it was about.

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

const written = draft => Boolean(draft) && draft.text.trim() !== ""

// Empties the box of the words that have `key`, and of no others.
function taken(id, key) {
  const draft = kept(id)
  if (draft?.key !== key) return
  keep(id, null)
  const box = document.getElementById(`${id}-body`)
  if (box && box.value === draft.text) {
    box.value = ""
    box.style.height = ""
  }
}

// The boxes there are, as the server last named them, and how to ask it
// which keys it has (RowDrafts).
let forms = null
let ask = null

async function settle() {
  if (!forms || !ask) return
  const waiting = [...keptIds()].map(id => [id, kept(id)])
  for (const [id, draft] of waiting) if (!written(draft) && !forms.includes(id)) keep(id, null)
  const drafts = waiting.filter(([_id, draft]) => written(draft))
  if (drafts.length === 0) return
  let known
  try {
    known = await ask(drafts.map(([_id, draft]) => draft.key))
  } catch (_error) {
    // The connection went. The boxes are named again when it is back.
    return
  }
  for (const [id, {key}] of drafts) {
    if (known.includes(key)) {
      taken(id, key)
      continue
    }
    // Things may have changed while the server answered.
    const draft = kept(id)
    if (forms.includes(id) || draft?.key !== key) continue
    const text = draft.about ? `About ${draft.about}:\n${draft.text}` : draft.text
    if (!moveToMessageBox(text)) continue
    keep(id, null)
    showToast(MOVED)
  }
}

function moveToMessageBox(text) {
  const box = document.getElementById("message-body")
  if (!box) return false
  box.value = box.value.trim() === "" ? text : `${box.value.trimEnd()}\n\n${text}`
  box.dispatchEvent(new Event("input", {bubbles: true}))
  return true
}

export function installRowReplies() {
  window.addEventListener("phx:needs:sent", ({detail}) => taken(detail.form, detail.key))
  window.addEventListener("phx:needs:refused", ({detail}) => {
    const draft = kept(detail.form)
    if (draft?.key === detail.key) keep(detail.form, {...draft, decision: detail.decision, about: detail.about})
  })
  // LiveView sends this after the patch that draws the line.
  window.addEventListener("phx:needs:noted", ({detail: {row}}) => {
    const note = document.getElementById(`${row}-note`) || document.getElementById(`${row}-line-note`)
    note?.scrollIntoView({block: "nearest"})
  })
  window.addEventListener("phx:needs:forms", ({detail}) => {
    forms = detail.forms
    return settle()
  })
}

// An element of the list that is always there, for the question which
// words the server has.
export const RowDrafts = {
  mounted() {
    ask = async keys => (await this.pushEvent("need_drafts", {keys})).taken
    settle()
  },
  destroyed() {
    ask = null
  },
}

export const RowReply = {
  mounted() {
    this.box = this.el.querySelector("textarea")
    this.key = this.el.querySelector("[data-message-key]")
    this.decision = this.el.querySelector("[data-message-decision]")
    const draft = kept(this.el.id)
    if (draft) this.box.value = draft.text
    this.grow()

    this.box.addEventListener("input", () => {
      const text = this.box.value
      this.write(text)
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
        const {key, decision} = draft?.text === text ? draft : this.write(text)
        this.key.value = key
        this.decision.value = decision ?? ""
      },
      true,
    )
  },
  // Other words are another message, about the same thing while any of the
  // earlier ones are left.
  write(text) {
    const before = kept(this.el.id)
    const {decision, about} = written(before) ? before : this.el.dataset
    const draft = text === "" ? null : {text, key: newKey(), decision, about}
    keep(this.el.id, draft)
    return draft
  },
  grow() {
    this.box.style.height = ""
    if (this.box.value !== "") this.box.style.height = `${this.box.scrollHeight}px`
  },
}
