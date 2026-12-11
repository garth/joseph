// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {accept, tail, render, clear, MAX_CHARS} from "../js/live_text.js"

test("only a newer message is shown, and only while recording or transcribing", () => {
  assert.equal(accept(0, "listening", {seq: 1}), true)
  assert.equal(accept(2, "listening", {seq: 2}), false, "a repeat")
  assert.equal(accept(3, "listening", {seq: 2}), false, "out of order")
  assert.equal(accept(1, "transcribing", {seq: 2}), true, "the last before the final text")
  assert.equal(accept(1, "idle", {seq: 2}), false, "after the final text")
  assert.equal(accept(1, "error", {seq: 2}), false)
  assert.equal(accept(0, "listening", {}), false)
})

test("short text is shown whole", () => {
  assert.deepEqual(tail({stable: "Ask Joseph to", tentative: "run NixOS"}), {
    stable: "Ask Joseph to",
    tentative: "run NixOS",
    cut: false,
  })
  assert.deepEqual(tail({stable: "", tentative: "Ask"}), {stable: "", tentative: "Ask", cut: false})
})

test("long text keeps its end, cut at a word, settled words first", () => {
  const stable = "one two three four five six"
  const {stable: s, tentative: t, cut} = tail({stable, tentative: "seven eight"}, 20)
  assert.equal(cut, true)
  assert.equal(t, "seven eight")
  assert.equal(s, "five six")
  assert.ok(s.length + 1 + t.length <= 20)

  const only = tail({stable: "", tentative: "alpha beta gamma delta"}, 11)
  assert.deepEqual(only, {stable: "", tentative: "gamma delta", cut: true})

  const words = Array.from({length: 100}, (_, i) => `word${i}`).join(" ")
  const big = tail({stable: words, tentative: "last"})
  assert.ok(big.stable.length + 1 + big.tentative.length <= MAX_CHARS)
  assert.ok(big.stable.endsWith("word99"))
  assert.ok(/^word\d+/.test(big.stable), "starts at a whole word")
})

// Just enough of an element for render().
function row() {
  const parts = {
    "[data-live-stable]": {textContent: ""},
    "[data-live-tentative]": {textContent: ""},
    "[data-live-cut]": {hidden: true},
  }
  return {hidden: true, parts, querySelector: selector => parts[selector]}
}

test("render fills the settled and tentative parts, and hides an empty row", () => {
  const el = row()
  render(el, {stable: "Ask Joseph to", tentative: "run NixOS"})
  assert.equal(el.hidden, false)
  assert.equal(el.parts["[data-live-stable]"].textContent, "Ask Joseph to")
  assert.equal(el.parts["[data-live-tentative]"].textContent, " run NixOS")
  assert.equal(el.parts["[data-live-cut]"].hidden, true)

  render(el, {stable: "", tentative: "Ask"})
  assert.equal(el.parts["[data-live-tentative]"].textContent, "Ask")

  clear(el)
  assert.equal(el.hidden, true)
  assert.equal(el.parts["[data-live-stable]"].textContent, "")
  assert.equal(el.parts["[data-live-tentative]"].textContent, "")

  render(null, {stable: "x"})
})
