import {test} from "node:test"
import assert from "node:assert/strict"
import {cancelsReply} from "../js/reply.js"

const key = (key, extra = {}) => ({key, defaultPrevented: false, isComposing: false, ...extra})
const box = {tagName: "TEXTAREA"}
const form = {contains: element => element === box}

test("Escape in the message box cancels the reply", () => {
  assert.equal(cancelsReply(key("Escape"), box, form), true)
})

test("Escape with the focus nowhere in particular cancels it too", () => {
  assert.equal(cancelsReply(key("Escape"), {tagName: "BODY"}, form), true)
  assert.equal(cancelsReply(key("Escape"), null, form), true)
})

test("Escape elsewhere, such as in a dialog or the topic list, is left alone", () => {
  assert.equal(cancelsReply(key("Escape"), {tagName: "BUTTON"}, form), false)
})

test("an Escape something else took, or one that ends a composition, is left alone", () => {
  assert.equal(cancelsReply(key("Escape", {defaultPrevented: true}), box, form), false)
  assert.equal(cancelsReply(key("Escape", {isComposing: true}), box, form), false)
  assert.equal(cancelsReply(key("Escape", {shiftKey: true}), box, form), false)
})

test("other keys do nothing", () => {
  assert.equal(cancelsReply(key("Enter"), box, form), false)
  assert.equal(cancelsReply(key("x"), box, form), false)
})
