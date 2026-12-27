// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {needsFocusTarget} from "../js/needs_focus.js"

// A row with its answer line and one of its buttons, and a box elsewhere.
function page({answered = true} = {}) {
  const body = {id: "body", isConnected: true}
  const button = {id: "need-q-1-reactions-0", isConnected: true, disabled: true}
  const elsewhere = {id: "message-body", isConnected: true}
  const row = {id: "need-q-1", contains: el => el === button}
  const els = {"need-q-1": row}
  if (answered) els["need-q-1-answer"] = {id: "need-q-1-answer"}
  return {body, button, elsewhere, byId: id => els[id] ?? null}
}

test("goes to the answered row when the pressed button was disabled", () => {
  const {body, button, byId} = page()
  assert.equal(needsFocusTarget("need-q-1", "answer", button, body, byId).id, "need-q-1-answer")
})

test("goes to the answered row when the focus fell back to the body", () => {
  const {body, byId} = page()
  assert.equal(needsFocusTarget("need-q-1", "answer", body, body, byId).id, "need-q-1-answer")
  assert.equal(needsFocusTarget("need-q-1", "answer", null, body, byId).id, "need-q-1-answer")
})

test("leaves a reader who went elsewhere where they are", () => {
  const {body, elsewhere, byId} = page()
  assert.equal(needsFocusTarget("need-q-1", "answer", elsewhere, body, byId), null)
})

test("leaves a button of the row that can still be pressed", () => {
  const {body, button, byId} = page()
  assert.equal(needsFocusTarget("need-q-1", "answer", {...button, disabled: false}, body, byId), null)
})

test("does nothing for a row that is not on the page, or not answered", () => {
  const {body, button, byId} = page({answered: false})
  assert.equal(needsFocusTarget("need-q-1", "answer", button, body, byId), null)
  assert.equal(needsFocusTarget("need-q-2", "answer", button, body, byId), null)
})

// Now was pressed on a row in Later: the button went with the row's place
// there, and the row is in the list with its own button.
test("goes to the row's own button when Now is gone", () => {
  const body = {id: "body", isConnected: true}
  const now = {id: "need-q-1-now", isConnected: false}
  const toggle = {id: "need-q-1-toggle"}
  const els = {"need-q-1": {id: "need-q-1", contains: () => false}, "need-q-1-toggle": toggle}
  const byId = id => els[id] ?? null

  assert.equal(needsFocusTarget("need-q-1", "toggle", now, body, byId), toggle)
  assert.equal(needsFocusTarget("need-q-1", "toggle", body, body, byId), toggle)
  assert.equal(needsFocusTarget("need-q-1", "answer", body, body, byId), null)
})
