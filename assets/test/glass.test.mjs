// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {displacement, isChromium} from "../js/glass.js"
import {edgeIndex, floatRoom, lifts, measured} from "../js/underlay.js"

const nav = (userAgent, brands) => ({userAgent, userAgentData: brands && {brands}})

test("the lens is only for Chromium, which is the one engine seen to draw it", () => {
  assert.equal(isChromium(nav("", [{brand: "Chromium"}, {brand: "Google Chrome"}])), true)
  assert.equal(isChromium(nav("", [{brand: "Microsoft Edge"}])), true)
  assert.equal(
    isChromium(nav("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0 Safari/537.36")),
    true,
  )
  // The Android app's WebView is Chromium too.
  assert.equal(isChromium(nav("Mozilla/5.0 (Linux; Android 16; wv) Chrome/159.0 Mobile Safari/537.36 JosephAndroid/1")), true)

  // Safari, and every browser on an iPhone, are WebKit whatever they say.
  assert.equal(
    isChromium(nav("Mozilla/5.0 (iPhone; CPU iPhone OS 27_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1")),
    false,
  )
  assert.equal(isChromium(nav("Mozilla/5.0 (iPhone) AppleWebKit/605.1.15 CriOS/159.0 Mobile/15E148 Safari/604.1")), false)
  assert.equal(isChromium(nav("Mozilla/5.0 (X11; Linux x86_64; rv:157.0) Gecko/20100101 Firefox/157.0")), false)
})

test("the lens bends the backdrop at the rim and leaves the middle alone", () => {
  const [w, h, radius, bezel] = [400, 56, 22, 14]

  // The middle of the bar does not move.
  assert.deepEqual(displacement(200, 28, w, h, radius, bezel), [0, 0])

  // At the left and right edges the push is across, outwards, at full strength.
  const [left] = displacement(0, 28, w, h, radius, bezel)
  const [right] = displacement(w - 1, 28, w, h, radius, bezel)
  assert.ok(left < -0.95, `left ${left}`)
  assert.ok(right > 0.95, `right ${right}`)

  // At the top it is upwards, and weaker further in.
  const [, top] = displacement(200, 0, w, h, radius, bezel)
  const [, lower] = displacement(200, 7, w, h, radius, bezel)
  assert.ok(top < -0.95, `top ${top}`)
  assert.ok(lower < 0 && lower > top, `lower ${lower}`)

  // In a corner it is along the diagonal.
  const [cx, cy] = displacement(2, 2, w, h, radius, bezel)
  assert.ok(cx < 0 && cy < 0 && Math.abs(cx - cy) < 0.05, `corner ${cx}, ${cy}`)
})

test("what floats over a list is measured in whole pixels, rounded up", () => {
  assert.equal(measured(88), "88px")
  assert.equal(measured(88.2), "89px")
  assert.equal(measured(0), "0px")
  assert.equal(measured(-3), "0px")
})

test("the frost's edge bar is the one nearest the open part of the list", () => {
  // An upper stack: the header, then the filter strip.
  const top = [{height: 52, float: false}, {height: 48, float: false}]
  assert.equal(edgeIndex(top, "top"), 1)

  // A lower stack: the jump button's wrapper has no height and the
  // "Working" line floats, so the message box is the edge.
  const bottom = [{height: 0, float: false}, {height: 26, float: true}, {height: 60, float: false}]
  assert.equal(edgeIndex(bottom, "bottom"), 2)

  assert.equal(edgeIndex([{height: 0, float: false}], "bottom"), -1)
  assert.equal(edgeIndex([], "top"), -1)
})

test("the list keeps room for what floats beside a stack", () => {
  assert.equal(floatRoom([], 8), 0)
  assert.equal(floatRoom([26], 8), 34)
  assert.equal(floatRoom([26, 10], 8), 52)
  // Something floating that is not shown takes no room.
  assert.equal(floatRoom([0], 8), 0)
})

test("what comes before a float as wide as the stack stands above it", () => {
  const jump = {height: 0}
  const line = {height: 26}
  const box = {height: 60}
  assert.deepEqual(lifts([jump, line, {height: 120, wide: true}, box], 8), [128, 128, 0, 0])
  // One that is hidden has no height, and lifts nothing.
  assert.deepEqual(lifts([jump, line, {height: 0, wide: true}, box], 8), [0, 0, 0, 0])
  // The line is not as wide as the stack, so the button stays beside it.
  assert.deepEqual(lifts([jump, line, box], 8), [0, 0, 0])
})
