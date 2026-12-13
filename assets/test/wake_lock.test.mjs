// Tests for assets/js/wake_lock.js with a fake navigator and document.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {keepAwake} from "../js/wake_lock.js"

const settle = () => new Promise(resolve => setImmediate(resolve))

function emitter() {
  const handlers = {}
  return {
    addEventListener: (name, fn) => { (handlers[name] ??= new Set()).add(fn) },
    removeEventListener: (name, fn) => handlers[name]?.delete(fn),
    emit: name => [...(handlers[name] ?? [])].forEach(fn => fn()),
    count: name => handlers[name]?.size ?? 0
  }
}

function setup({visible = true, refuse = false} = {}) {
  const doc = Object.assign(emitter(), {visibilityState: visible ? "visible" : "hidden"})
  const win = emitter()
  const logs = []
  const locks = []
  const nav = {
    wakeLock: {
      request: async type => {
        assert.equal(type, "screen")
        if (refuse) throw Object.assign(new Error("no"), {name: "NotAllowedError"})
        const lock = Object.assign(emitter(), {released: false})
        lock.release = async () => { lock.released = true; lock.emit("release") }
        locks.push(lock)
        return lock
      }
    }
  }
  const env = {navigator: nav, document: doc, window: win, log: (...a) => logs.push(a)}
  return {env, doc, win, logs, locks, nav}
}

test("requests a screen lock at load when the page is visible", async () => {
  const {env, locks} = setup()
  keepAwake(env)
  await settle()
  assert.equal(locks.length, 1)
})

test("waits while the page is hidden and asks when it is shown", async () => {
  const {env, doc, locks} = setup({visible: false})
  keepAwake(env)
  await settle()
  assert.equal(locks.length, 0)
  doc.visibilityState = "visible"
  doc.emit("visibilitychange")
  await settle()
  assert.equal(locks.length, 1)
})

test("asks again after the browser releases the lock", async () => {
  const {env, doc, locks} = setup()
  keepAwake(env)
  await settle()
  doc.visibilityState = "hidden"
  doc.emit("visibilitychange")
  await locks[0].release()
  doc.visibilityState = "visible"
  doc.emit("visibilitychange")
  await settle()
  assert.equal(locks.length, 2)
})

test("does not ask twice while a lock is held or a request is out", async () => {
  const {env, doc, win, locks} = setup()
  keepAwake(env)
  doc.emit("visibilitychange")
  win.emit("pageshow")
  await settle()
  doc.emit("visibilitychange")
  await settle()
  assert.equal(locks.length, 1)
})

test("a request answered after the page was hidden is released", async () => {
  const {env, doc, locks} = setup()
  keepAwake(env)
  doc.visibilityState = "hidden"
  await settle()
  assert.equal(locks[0].released, true)
})

test("a browser without the API is left alone", () => {
  const {env, logs} = setup()
  env.navigator = {}
  const result = keepAwake(env)
  assert.equal(result.supported, false)
  assert.equal(logs.length, 1)
  result.stop()
})

test("a refusal is logged and not thrown", async () => {
  const {env, logs, locks} = setup({refuse: true})
  keepAwake(env)
  await settle()
  assert.equal(locks.length, 0)
  assert.deepEqual(logs[0], ["Wake lock: not granted", "NotAllowedError"])
})

test("stop releases the lock and removes the listeners", async () => {
  const {env, doc, win, locks} = setup()
  const handle = keepAwake(env)
  await settle()
  handle.stop()
  assert.equal(locks[0].released, true)
  assert.equal(doc.count("visibilitychange"), 0)
  assert.equal(win.count("pageshow"), 0)
})
