import {test} from "node:test"
import assert from "node:assert/strict"
import {assistStep, afterText, madeUp, spoken} from "../js/assist.js"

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

// What Elixir's String.trim takes from around a text, which
// test/joseph/phone/unlock_test.exs holds it to.
const TRIMMED = [
  9, 10, 11, 12, 13, 32, 133, 160, 5760, 8192, 8193, 8194, 8195, 8196, 8197, 8198, 8199, 8200, 8201, 8202, 8232, 8233,
  8239, 8287, 12288,
]

test("the words that are signed are trimmed as the server trims them", () => {
  assert.equal(spoken("  Send the report\r\nto Dana \n"), "Send the report\nto Dana")
  assert.equal(spoken("\u0085Send it\u0085"), "Send it")
  assert.equal(spoken("\ufeffSend it\ufeff"), "\ufeffSend it\ufeff")
  assert.equal(spoken(" \n "), "")

  const taken = []
  for (let code = 0; code <= 0xffff; code++) {
    if (code >= 0xd800 && code <= 0xdfff) continue
    if (spoken(String.fromCharCode(code)) === "") taken.push(code)
  }
  assert.deepEqual(taken, TRIMMED)
})
