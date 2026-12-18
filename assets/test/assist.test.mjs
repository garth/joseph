import {test} from "node:test"
import assert from "node:assert/strict"
import {assistStep, afterText, madeUp} from "../js/assist.js"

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

// Whisper writes words of its own when it hears little or nothing: on the
// Pixel a quiet room once gave "I have a question.", which the assistant
// would have sent.

test("words heard faintly are shown and not sent", () => {
  assert.equal(afterText({text: "Book a table", wasEmpty: true, faint: true}), "unsure")
  assert.equal(afterText({text: "Book a table", wasEmpty: true, faint: false}), "send")
})

test("the phrases Whisper makes up from noise are shown and not sent", () => {
  for (const text of ["I have a question.", "Thank you.", " thank you ", "Thanks for watching!", "You", "Bye.", "...", "Okay."]) {
    assert.equal(madeUp(text), true, text)
    assert.equal(afterText({text, wasEmpty: true}), "unsure", text)
  }
  for (const text of ["I have a question about the build", "Thank you, that's all for today", "Book a table"]) {
    assert.equal(madeUp(text), false, text)
  }
})

test("a draft and a dictation that ran to its longest stay as they were", () => {
  assert.equal(afterText({text: "Thank you.", wasEmpty: false, faint: true}), "draft")
  assert.equal(afterText({text: "Thank you.", wasEmpty: true, faint: true, limited: true}), "long")
  assert.equal(afterText({text: "", wasEmpty: true, faint: true}), "nothing")
})
