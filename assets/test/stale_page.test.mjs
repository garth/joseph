import {test} from "node:test"
import assert from "node:assert/strict"
import {reloadAddress, takeReloaded} from "../js/stale_page.js"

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

test("the address to reload at keeps the query and the fragment, with the mark set", () => {
  assert.equal(reloadAddress("https://joseph.example/history?a=1#end", "v2"), "/history?a=1&_reloaded=v2#end")
  assert.equal(reloadAddress("https://joseph.example/?_reloaded=v1", "v2"), "/?_reloaded=v2")
})
