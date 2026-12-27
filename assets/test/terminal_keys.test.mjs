// What the terminal's touch keys send, and what text from an on-screen
// keyboard becomes (terminal_keys.js).
import {test} from "node:test"
import assert from "node:assert/strict"
import {inputData, keyData, withCtrl} from "../js/terminal_keys.js"

test("the arrows follow the mode the program has set", () => {
  assert.deepEqual(["up", "down", "right", "left"].map(name => keyData(name)), ["\x1b[A", "\x1b[B", "\x1b[C", "\x1b[D"])
  assert.deepEqual(
    ["up", "down", "right", "left"].map(name => keyData(name, {application: true})),
    ["\x1bOA", "\x1bOB", "\x1bOC", "\x1bOD"]
  )
})

test("the other keys send what a real keyboard does, in either mode", () => {
  for (const application of [false, true]) {
    assert.equal(keyData("esc", {application}), "\x1b")
    assert.equal(keyData("tab", {application}), "\t")
    assert.equal(keyData("shift-tab", {application}), "\x1b[Z")
    assert.equal(keyData("enter", {application}), "\r")
    assert.equal(keyData("ctrl-c", {application}), "\x03")
    assert.equal(keyData("ctrl-x", {application}), "\x18")
  }
  assert.equal(keyData("unknown"), "")
})

test("Ctrl turns one character into its code and leaves the rest alone", () => {
  assert.equal(withCtrl("c"), "\x03")
  assert.equal(withCtrl("C"), "\x03")
  assert.equal(withCtrl("["), "\x1b")
  assert.equal(withCtrl(" "), "\x00")
  assert.equal(withCtrl("?"), "\x7f")
  for (const text of ["1", "é", "yes", "\x1b[A", "\r"]) assert.equal(withCtrl(text), text)
})

test("text from an on-screen keyboard is sent, ASCII included", () => {
  const input = (inputType, data = null, isComposing = false) => inputData({inputType, data, isComposing})
  assert.equal(input("insertText", "1"), "1")
  assert.equal(input("insertText", "y"), "y")
  assert.equal(input("insertText", " "), " ")
  assert.equal(input("insertText", "é"), "é")
  assert.equal(input("insertText", "a\nb"), "a\rb")
  assert.equal(input("insertLineBreak"), "\r")
  assert.equal(input("deleteContentBackward"), "\x7f")
  // Text still being composed is sent by ghostty-web when it is finished.
  assert.equal(input("insertCompositionText", "に", true), "")
  assert.equal(input("insertText", "n", true), "")
  // A paste goes to the server by another way.
  assert.equal(input("insertFromPaste", "rm"), "")
  assert.equal(input("insertText"), "")
})
