// What the terminal's touch keys send, and what a change of the text in its
// hidden field becomes (terminal_keys.js).
import {test} from "node:test"
import assert from "node:assert/strict"
import {difference, keyData, withCtrl} from "../js/terminal_keys.js"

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

test("a change of the text is sent as Backspaces and what is new", () => {
  assert.equal(difference("", "1"), "1")
  assert.equal(difference("the", "the cat"), " cat")
  assert.equal(difference("the", "the"), "")
  assert.equal(difference("teh", "the"), "\x7f\x7fhe")
  assert.equal(difference("ok the", "ok "), "\x7f\x7f\x7f")
  // A character is one Backspace, however JavaScript stores it.
  assert.equal(difference("a😀", "aé"), "\x7fé")
  assert.equal(difference("", "a\nb"), "a\rb")
})
