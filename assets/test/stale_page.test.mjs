import {test} from "node:test"
import assert from "node:assert/strict"
import {takeReloaded} from "../js/stale_page.js"

test("the reload's mark is taken out of the address, and the rest kept", () => {
  assert.deepEqual(takeReloaded("https://joseph.example/history?_reloaded=abc#history-end-mark"), {
    reloaded: "abc",
    address: "/history#history-end-mark",
  })
  assert.deepEqual(takeReloaded("https://joseph.example/?settings=1&_reloaded=abc"), {
    reloaded: "abc",
    address: "/?settings=1",
  })
})

test("an address with no mark is left as it is", () => {
  assert.deepEqual(takeReloaded("https://joseph.example/?settings=1#x"), {reloaded: null, address: null})
})
