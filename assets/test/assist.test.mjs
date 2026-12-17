import {test} from "node:test"
import assert from "node:assert/strict"
import {assistStep, afterText} from "../js/assist.js"

test("a message box for Joseph's conversation starts the dictation", () => {
  assert.equal(assistStep({joseph: true, path: "/"}), "start")
  assert.equal(assistStep({joseph: true, path: "/topics/3"}), "start")
})

test("the conversation still being drawn, or the login page, waits", () => {
  assert.equal(assistStep({joseph: false, path: "/"}), "wait")
  assert.equal(assistStep({joseph: false, path: "/login"}), "wait")
  assert.equal(assistStep({joseph: false, path: "/login/abc"}), "wait")
})

test("any other page goes to the conversation", () => {
  assert.equal(assistStep({joseph: false, path: "/sessions/1"}), "home")
  assert.equal(assistStep({joseph: false, path: "/schedules"}), "home")
})

test("words are sent only if the box held nothing else", () => {
  assert.equal(afterText({text: "Book a table", wasEmpty: true}), "send")
  assert.equal(afterText({text: "Book a table", wasEmpty: false}), "draft")
  assert.equal(afterText({text: "  ", wasEmpty: true}), "nothing")
  assert.equal(afterText({text: "", wasEmpty: false}), "nothing")
})

test("words with more in the box by the end, or with files waiting, are a draft", () => {
  assert.equal(afterText({text: "Book a table", wasEmpty: true, box: "Book a table"}), "send")
  assert.equal(afterText({text: "Book a table", wasEmpty: true, box: " Book a table\n"}), "send")
  assert.equal(afterText({text: "Book a table", wasEmpty: true, box: "https://example.com Book a table"}), "draft")
  assert.equal(afterText({text: "Book a table", wasEmpty: true, box: "Book a table", attached: true}), "draft")
  assert.equal(afterText({text: "", wasEmpty: true, attached: true}), "nothing")
})

test("the words of a dictation that ran to its longest are kept, not sent", () => {
  assert.equal(afterText({text: "Talk nearby", wasEmpty: true, box: "Talk nearby", limited: true}), "long")
  assert.equal(afterText({text: "", wasEmpty: true, limited: true}), "nothing")
})
