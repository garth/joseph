import {test} from "node:test"
import assert from "node:assert/strict"

import {confirmOptions, trapStep} from "../js/confirm_dialog.js"

// An element with only the attributes the dialog reads.
const element = attributes => ({getAttribute: name => attributes[name] ?? null})

test("the dialog says what the element's data-confirm attributes say", () => {
  assert.deepEqual(
    confirmOptions(
      element({
        "data-confirm": "Reset the conversation?",
        "data-confirm-detail": "Joseph starts afresh, and this one is kept in History. Tasks carry on.",
        "data-confirm-action": "Reset",
        "data-confirm-tone": "danger",
      }),
    ),
    {
      title: "Reset the conversation?",
      detail: "Joseph starts afresh, and this one is kept in History. Tasks carry on.",
      action: "Reset",
      dismiss: "Cancel",
      tone: "danger",
    },
  )
})

test("a bare data-confirm asks with the browser box's own buttons", () => {
  assert.deepEqual(confirmOptions(element({"data-confirm": "Go on?"})), {
    title: "Go on?",
    detail: null,
    action: "OK",
    dismiss: "Cancel",
    tone: "default",
  })
})

test("blank attributes fall back, and only danger is a tone", () => {
  const options = confirmOptions(
    element({
      "data-confirm": "  ",
      "data-confirm-detail": " ",
      "data-confirm-action": "",
      "data-confirm-dismiss": "Keep it running",
      "data-confirm-tone": "loud",
    }),
  )
  assert.equal(options.title, "Are you sure?")
  assert.equal(options.detail, null)
  assert.equal(options.action, "OK")
  assert.equal(options.dismiss, "Keep it running")
  assert.equal(options.tone, "default")
})

test("Tab goes round the buttons, and Shift+Tab the other way", () => {
  assert.equal(trapStep(2, 0, false), 1)
  assert.equal(trapStep(2, 1, false), 0)
  assert.equal(trapStep(2, 0, true), 1)
  assert.equal(trapStep(2, 1, true), 0)
  assert.equal(trapStep(3, 2, false), 0)
})

test("from outside the buttons Tab goes to the first, Shift+Tab to the last", () => {
  assert.equal(trapStep(2, -1, false), 0)
  assert.equal(trapStep(2, -1, true), 1)
  assert.equal(trapStep(0, -1, false), -1)
})
