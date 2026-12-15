import {test} from "node:test"
import assert from "node:assert/strict"
import {clears} from "../js/notification_clear.js"

const session = "0b0e4f0a-58a5-4a39-9a4d-3d6a0a5e8c11"

test("the front page clears what Joseph said, the catch-up and every request", () => {
  assert.equal(clears(`message-${session}-12`, "/"), true)
  assert.equal(clears("catch-up", "/"), true)
  assert.equal(clears(`permission-${session}-7`, "/"), true)
})

test("a session's page clears that session's requests and nothing else", () => {
  assert.equal(clears(`permission-${session}-7`, `/sessions/${session}`), true)
  assert.equal(clears(`permission-${session}-7`, `/sessions/${session}/`), true)
  assert.equal(clears("permission-another-7", `/sessions/${session}`), false)
  assert.equal(clears(`message-${session}-12`, `/sessions/${session}`), false)
  assert.equal(clears("catch-up", `/sessions/${session}`), false)
})

test("other pages clear nothing", () => {
  for (const path of ["/settings", "/schedules", "/history/3", "/memory", "/sessions"]) {
    assert.equal(clears(`message-${session}-12`, path), false)
    assert.equal(clears(`permission-${session}-7`, path), false)
    assert.equal(clears("catch-up", path), false)
  }
})

test("a test notification and one with no tag are left alone", () => {
  assert.equal(clears("test", "/"), false)
  assert.equal(clears(undefined, "/"), false)
  assert.equal(clears("", "/"), false)
  assert.equal(clears("message-x", undefined), false)
})
