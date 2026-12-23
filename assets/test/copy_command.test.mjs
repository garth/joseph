import {test} from "node:test"
import assert from "node:assert/strict"

import {copyMessage, installCopyCommand, writeClipboard} from "../js/copy_command.js"

// An element with only the attributes the module reads.
const element = attributes => ({
  attributes: {...attributes},
  getAttribute(name) {
    return this.attributes[name] ?? null
  },
  setAttribute(name, value) {
    this.attributes[name] = value
  },
  removeAttribute(name) {
    delete this.attributes[name]
  },
})

// A document that keeps its click listener, to be called by hand.
const fakeDocument = () => {
  const doc = {listener: null}
  doc.addEventListener = (type, fn) => type === "click" && (doc.listener = fn)
  doc.removeEventListener = (type, fn) => doc.listener === fn && (doc.listener = null)
  return doc
}

// A click on `target`, whose closest data-copy-command is `button`.
const click = (doc, button) => {
  const event = {
    prevented: false,
    target: {closest: selector => (selector === "[data-copy-command]" ? button : null)},
    preventDefault() {
      this.prevented = true
    },
  }
  return doc.listener(event).then(() => event)
}

test("the toast says what the button's data-copied says", () => {
  const button = element({"data-copied": " SSH command copied. Paste it into your terminal. "})
  assert.equal(copyMessage(button, true), "SSH command copied. Paste it into your terminal.")
  assert.equal(copyMessage(element({}), true), "Copied.")
  assert.equal(copyMessage(button, false), "The browser did not allow the copy.")
})

test("a click on a button copies its command and shows the toast", async () => {
  const doc = fakeDocument()
  const toast = element({})
  const written = []
  const undo = installCopyCommand(toast, {
    doc,
    write: async text => written.push(text) > 0,
  })

  const command = `ssh -t garth@joseph.example 'cd '\\''/srv/my app'\\'' && exec "$SHELL" -l'`
  const button = element({"data-copy-command": command, "data-copied": "SSH command copied."})
  const event = await click(doc, button)

  assert.deepEqual(written, [command])
  assert.equal(event.prevented, true)
  assert.equal(toast.textContent, "SSH command copied.")
  assert.ok("data-shown" in toast.attributes)

  undo()
  assert.equal(doc.listener, null)
})

test("a refused copy says so", async () => {
  const doc = fakeDocument()
  const toast = element({})
  const undo = installCopyCommand(toast, {doc, write: async () => false})
  await click(doc, element({"data-copy-command": "ssh -t host 'cd /srv && exec \"$SHELL\" -l'"}))
  assert.equal(toast.textContent, "The browser did not allow the copy.")
  undo()
})

test("a click elsewhere is left alone", async () => {
  const doc = fakeDocument()
  const toast = element({})
  let wrote = false
  const undo = installCopyCommand(toast, {doc, write: async () => (wrote = true)})
  const event = await click(doc, null)
  assert.equal(wrote, false)
  assert.equal(event.prevented, false)
  assert.equal(toast.textContent, undefined)
  undo()
})

test("the clipboard is written through the Clipboard API where there is one", async () => {
  const got = []
  const nav = {clipboard: {writeText: async text => got.push(text)}}
  assert.equal(await writeClipboard("ssh host", {nav, doc: {}}), true)
  assert.deepEqual(got, ["ssh host"])
})

test("without the Clipboard API a hidden text area is copied from", async () => {
  const appended = []
  const area = {
    style: {},
    setAttribute() {},
    select() {
      this.selected = true
    },
    remove() {
      this.removed = true
    },
  }
  const focused = {focus() {
    this.focused = true
  }}
  const doc = {
    activeElement: focused,
    createElement: () => area,
    body: {appendChild: el => appended.push(el)},
    execCommand: name => name === "copy" && area.selected,
  }
  assert.equal(await writeClipboard("ssh host", {nav: {}, doc}), true)
  assert.equal(area.value, "ssh host")
  assert.equal(area.removed, true)
  assert.equal(focused.focused, true)
})
