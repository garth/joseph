import test from "node:test"
import assert from "node:assert/strict"

import {keyBytes, subscribeAfresh} from "../js/push_subscription.js"

// A browser's PushManager: while it holds a subscription, `subscribe`
// gives that one back.
function pushManager(held) {
  let count = 0
  const make = endpoint => ({endpoint, unsubscribe: async () => { manager.held = null; return true }})
  const manager = {
    held: held && make(held),
    options: null,
    getSubscription: async () => manager.held,
    subscribe: async options => {
      manager.options = options
      manager.held ||= make(`new-${++count}`)
      return manager.held
    },
  }
  return manager
}

test("turning notifications on again takes a new subscription", async () => {
  const manager = pushManager("refused")
  assert.equal((await subscribeAfresh(manager, "AQID")).endpoint, "new-1")
})

test("a browser with no subscription takes one under the server's key", async () => {
  const manager = pushManager(null)
  assert.equal((await subscribeAfresh(manager, "AQID")).endpoint, "new-1")
  assert.deepEqual(manager.options, {userVisibleOnly: true, applicationServerKey: new Uint8Array([1, 2, 3])})
})

test("the key is read as base64url without padding", () => {
  assert.deepEqual(keyBytes("-_8"), new Uint8Array([0xfb, 0xff]))
})
