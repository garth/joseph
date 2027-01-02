import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {BUSY_MAX_MS, onReload, reloadAddress, takeReloaded} from "../js/stale_page.js"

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

// The reload's wait for a busy page, with the test's own clock.
function reloading(t, busy) {
  t.mock.timers.enable({apis: ["setTimeout", "Date"]})
  globalThis.window = globalThis
  t.after(() => delete globalThis.window)
  const replaced = []
  const location = {href: "https://joseph.example/", replace: address => replaced.push(address)}
  onReload(null, busy, location)({detail: {version: "v2"}})
  return replaced
}

test("a busy page is reloaded once it has been free for two looks", t => {
  let busy = true
  const replaced = reloading(t, () => busy)
  t.mock.timers.tick(60_000)
  assert.deepEqual(replaced, [])
  busy = false
  t.mock.timers.tick(1000)
  assert.deepEqual(replaced, [])
  t.mock.timers.tick(1000)
  assert.deepEqual(replaced, ["/?_reloaded=v2"])
})

test("a page that stays busy is reloaded all the same after twenty minutes", t => {
  assert.equal(BUSY_MAX_MS, 20 * 60_000)
  // A dictation that never ends, or a fault that leaves the page busy,
  // must not keep it on old files for good.
  const replaced = reloading(t, () => true)
  t.mock.timers.tick(BUSY_MAX_MS - 1000)
  assert.deepEqual(replaced, [])
  t.mock.timers.tick(2000)
  assert.deepEqual(replaced, ["/?_reloaded=v2"])
  // And only once.
  t.mock.timers.tick(BUSY_MAX_MS)
  assert.equal(replaced.length, 1)
})

test("app.js holds both reloads back for the assistant's words and for any dictation", () => {
  // Review of #298, point 13: the browser tests call onReload and
  // holdOwnReload themselves, so they pass whether or not app.js does.
  const app = readFileSync(new URL("../js/app.js", import.meta.url), "utf8")

  assert.match(app, /^import \{holdOwnReload, onReload, takeReloaded\} from "\.\/stale_page"$/m)
  assert.match(app, /^import \{Dictation, dictationBusy\} from "\.\/dictation"$/m)
  assert.match(app, /^const busy = \(\) => assistBusy\(\) \|\| dictationBusy\(\)$/m)
  // The server's reload, and LiveView's own on the one LiveSocket.
  assert.match(app, /^window\.addEventListener\("phx:joseph:reload", onReload\(reloaded, busy\)\)$/m)
  assert.equal(app.match(/new LiveSocket\(/g)?.length, 1)
  assert.match(app, /^const liveSocket = new LiveSocket\(/m)
  assert.match(app, /^holdOwnReload\(liveSocket, busy\)$/m)
  assert.ok(app.indexOf("holdOwnReload(liveSocket, busy)") < app.indexOf("liveSocket.connect()"))
})
