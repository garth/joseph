// Tests for assets/js/wake_lock.js with a fake navigator, document and
// storage.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {
  keepAwake,
  sentence,
  screenReason,
  KeepScreenOnSetting,
  STORAGE_KEY,
  DICTATION,
  READ_ALOUD
} from "../js/wake_lock.js"

const settle = () => new Promise(resolve => setImmediate(resolve))

function emitter() {
  const handlers = {}
  return {
    addEventListener: (name, fn) => { (handlers[name] ??= new Set()).add(fn) },
    removeEventListener: (name, fn) => handlers[name]?.delete(fn),
    emit: (name, event) => [...(handlers[name] ?? [])].forEach(fn => fn(event)),
    count: name => handlers[name]?.size ?? 0
  }
}

function setup({visible = true, refuse = false, on = true, hold = false} = {}) {
  const doc = Object.assign(emitter(), {visibilityState: visible ? "visible" : "hidden"})
  const win = emitter()
  const logs = []
  const locks = []
  const items = new Map(on ? [[STORAGE_KEY, "1"]] : [])
  const storage = {
    getItem: key => items.get(key) ?? null,
    setItem: (key, value) => items.set(key, value),
    removeItem: key => items.delete(key)
  }
  const controls = {refuse, answers: []}
  const nav = {
    wakeLock: {
      request: async type => {
        assert.equal(type, "screen")
        if (hold) await new Promise(resolve => controls.answers.push(resolve))
        if (controls.refuse) throw Object.assign(new Error("no"), {name: "NotAllowedError"})
        const lock = Object.assign(emitter(), {released: false})
        lock.release = async () => { lock.released = true; lock.emit("release") }
        locks.push(lock)
        return lock
      }
    }
  }
  const env = {navigator: nav, document: doc, window: win, storage, log: (...a) => logs.push(a)}
  const show = state => {
    doc.visibilityState = state
    doc.emit("visibilitychange")
  }
  const held = () => locks.filter(lock => !lock.released).length
  return {env, doc, win, logs, locks, items, controls, show, held}
}

test("is off until it is chosen, and then asks for nothing", async () => {
  const {env, locks, show} = setup({on: false})
  const awake = keepAwake(env)
  show("hidden")
  show("visible")
  await settle()
  assert.equal(awake.enabled(), false)
  assert.equal(awake.state(), "off")
  assert.equal(locks.length, 0)
})

test("switching it on takes a lock at once and stores the choice", async () => {
  const {env, items, held} = setup({on: false})
  const awake = keepAwake(env)
  awake.set(true)
  await settle()
  assert.equal(held(), 1)
  assert.equal(awake.state(), "held")
  assert.equal(items.get(STORAGE_KEY), "1")
})

test("switching it off lets the lock go at once and forgets the choice", async () => {
  const {env, items, held} = setup()
  const awake = keepAwake(env)
  await settle()
  awake.set(false)
  assert.equal(held(), 0)
  assert.equal(awake.state(), "off")
  assert.equal(items.has(STORAGE_KEY), false)
})

test("a stored choice is taken up when the page loads", async () => {
  const {env, held} = setup()
  const awake = keepAwake(env)
  await settle()
  assert.equal(held(), 1)
  assert.equal(awake.enabled(), true)
})

test("a hidden page lets the lock go, and takes it again on return", async () => {
  const {env, show, held, locks} = setup()
  const awake = keepAwake(env)
  await settle()
  show("hidden")
  assert.equal(held(), 0)
  assert.equal(awake.state(), "waiting")
  show("visible")
  await settle()
  assert.equal(held(), 1)
  assert.equal(locks.length, 2)
})

test("a page being left lets the lock go, and takes it again if shown", async () => {
  const {env, win, held} = setup()
  keepAwake(env)
  await settle()
  win.emit("pagehide")
  assert.equal(held(), 0)
  win.emit("pageshow")
  await settle()
  assert.equal(held(), 1)
})

test("waits while the page is hidden and asks when it is shown", async () => {
  const {env, show, locks} = setup({visible: false})
  keepAwake(env)
  await settle()
  assert.equal(locks.length, 0)
  show("visible")
  await settle()
  assert.equal(locks.length, 1)
})

test("does not ask twice while a lock is held or a request is out", async () => {
  const {env, show, win, locks} = setup()
  keepAwake(env)
  show("visible")
  win.emit("pageshow")
  await settle()
  show("visible")
  await settle()
  assert.equal(locks.length, 1)
})

test("a request answered after the page was hidden is released", async () => {
  const {env, show, held, controls} = setup({hold: true})
  keepAwake(env)
  show("hidden")
  controls.answers.shift()()
  await settle()
  assert.equal(held(), 0)
})

test("a request answered after it was switched off is released", async () => {
  const {env, held, controls} = setup({hold: true})
  const awake = keepAwake(env)
  awake.set(false)
  controls.answers.shift()()
  await settle()
  assert.equal(held(), 0)
  assert.equal(awake.state(), "off")
})

test("a refusal that came of hiding the page is asked again, not reported", async () => {
  const {env, show, controls} = setup({hold: true, refuse: true})
  const awake = keepAwake(env)
  show("hidden")
  show("visible")
  controls.answers.shift()()
  await settle()
  assert.equal(awake.state(), "waiting")
  assert.equal(controls.answers.length, 1)
})

test("a refusal is reported, not thrown or retried until the page is shown again", async () => {
  const {env, show, logs, locks, controls} = setup({refuse: true})
  const awake = keepAwake(env)
  const seen = []
  awake.subscribe(state => seen.push(state))
  await settle()
  assert.equal(locks.length, 0)
  assert.equal(awake.state(), "refused")
  assert.deepEqual(seen, ["refused"])
  assert.deepEqual(logs, [["Wake lock: not granted", "NotAllowedError"]])
  controls.refuse = false
  show("hidden")
  show("visible")
  await settle()
  assert.equal(awake.state(), "held")
})

test("switching off and on asks again after a refusal", async () => {
  const {env, controls, held} = setup({refuse: true})
  const awake = keepAwake(env)
  await settle()
  controls.refuse = false
  awake.set(false)
  awake.set(true)
  await settle()
  assert.equal(held(), 1)
})

test("a lock the browser takes back from a page on screen is reported", async () => {
  const {env, locks} = setup()
  const awake = keepAwake(env)
  await settle()
  await locks[0].release()
  await settle()
  assert.equal(awake.state(), "released")
  assert.equal(locks.length, 1)
})

test("follows the choice made in another tab", async () => {
  const {env, win, items, held} = setup()
  const awake = keepAwake(env)
  await settle()
  items.delete(STORAGE_KEY)
  win.emit("storage", {key: STORAGE_KEY})
  assert.equal(held(), 0)
  assert.equal(awake.enabled(), false)
})

test("storage that refuses leaves it off, and the choice holds on the page", async () => {
  const {env, held} = setup()
  const fail = () => { throw new Error("blocked") }
  env.storage = {getItem: fail, setItem: fail, removeItem: fail}
  const awake = keepAwake(env)
  assert.equal(awake.enabled(), false)
  awake.set(true)
  await settle()
  assert.equal(held(), 1)
})

test("a browser without the API is left alone", () => {
  const {env, items} = setup({on: false})
  env.navigator = {}
  const awake = keepAwake(env)
  assert.equal(awake.supported, false)
  assert.equal(awake.state(), "unsupported")
  awake.set(true)
  assert.equal(awake.enabled(), false)
  assert.equal(items.has(STORAGE_KEY), false)
  awake.stop()
})

test("stop releases the lock and removes the listeners", async () => {
  const {env, doc, win, held} = setup()
  const awake = keepAwake(env)
  await settle()
  awake.stop()
  assert.equal(held(), 0)
  assert.equal(doc.count("visibilitychange"), 0)
  for (const name of ["pageshow", "pagehide", "storage"]) assert.equal(win.count(name), 0)
})

test("a reason holds the lock with the setting off, until it is given back", async () => {
  const {env, held} = setup({on: false})
  const awake = keepAwake(env)
  const release = awake.hold(READ_ALOUD)
  await settle()
  assert.equal(held(), 1)
  assert.equal(awake.enabled(), false)
  assert.equal(awake.state(), "off")
  release()
  await settle()
  assert.equal(held(), 0)
  assert.deepEqual(awake.reasons(), [])
})

test("with the setting on, a reason that ends leaves the lock", async () => {
  const {env, held, locks} = setup()
  const awake = keepAwake(env)
  awake.hold(DICTATION)()
  await settle()
  assert.equal(held(), 1)
  assert.equal(locks.length, 1)
})

test("of two reasons, one ending does not drop the other", async () => {
  const {env, held, locks} = setup({on: false})
  const awake = keepAwake(env)
  const dictation = screenReason(DICTATION, () => awake)
  const reading = screenReason(READ_ALOUD, () => awake)
  reading(true)
  dictation(true)
  await settle()
  reading(false)
  // A second time changes nothing.
  reading(false)
  await settle()
  assert.equal(held(), 1)
  assert.deepEqual(awake.reasons(), [DICTATION])
  dictation(false)
  await settle()
  assert.equal(held(), 0)
  assert.equal(locks.length, 1)
})

test("two holders of one name are given back one at a time", async () => {
  const {env, held} = setup({on: false})
  const awake = keepAwake(env)
  const first = screenReason(DICTATION, () => awake)
  const second = screenReason(DICTATION, () => awake)
  first(true)
  first(true)
  second(true)
  second(false)
  await settle()
  assert.equal(held(), 1)
  first(false)
  await settle()
  assert.equal(held(), 0)
})

test("a reason that ends as the next begins keeps the same lock", async () => {
  const {env, held, locks} = setup({on: false})
  const awake = keepAwake(env)
  const reading = screenReason(READ_ALOUD, () => awake)
  reading(true)
  await settle()
  // One reply read, and the next begun.
  reading(false)
  reading(true)
  await settle()
  assert.equal(held(), 1)
  assert.equal(locks.length, 1)
})

test("switching the setting off leaves a reason its lock, and on again says it is held", async () => {
  const {env, held} = setup()
  const awake = keepAwake(env)
  const seen = []
  awake.subscribe(state => seen.push(state))
  const release = awake.hold(DICTATION)
  await settle()
  awake.set(false)
  assert.equal(held(), 1)
  assert.equal(awake.state(), "off")
  awake.set(true)
  assert.equal(awake.state(), "held")
  awake.set(false)
  release()
  await settle()
  assert.equal(held(), 0)
  assert.deepEqual(seen, ["held", "off", "held", "off"])
})

test("a hidden page lets a reason's lock go, and takes it again while the reason stands", async () => {
  const {env, show, win, held, locks} = setup({on: false})
  const awake = keepAwake(env)
  const release = awake.hold(DICTATION)
  await settle()
  show("hidden")
  assert.equal(held(), 0)
  show("visible")
  await settle()
  assert.equal(held(), 1)
  win.emit("pagehide")
  assert.equal(held(), 0)
  win.emit("pageshow")
  await settle()
  assert.equal(held(), 1)
  show("hidden")
  release()
  show("visible")
  await settle()
  assert.equal(held(), 0)
  assert.equal(locks.length, 3)
})

test("a refusal says nothing with the setting off, and the next reason asks again", async () => {
  const {env, controls, held} = setup({on: false, refuse: true})
  const awake = keepAwake(env)
  const seen = []
  awake.subscribe(state => seen.push(state))
  const {box, line} = section(awake)
  const release = awake.hold(DICTATION)
  await settle()
  assert.equal(box.checked, false)
  assert.equal(line.textContent, sentence("off"))
  assert.deepEqual(seen, [])
  release()
  await settle()
  controls.refuse = false
  awake.hold(DICTATION)
  await settle()
  assert.equal(held(), 1)
  assert.deepEqual(seen, [])
})

test("a request answered after its reason was given back is released", async () => {
  const {env, held, controls, locks} = setup({on: false, hold: true})
  const awake = keepAwake(env)
  awake.hold(DICTATION)()
  await settle()
  controls.answers.shift()()
  await settle()
  assert.equal(locks.length, 1)
  assert.equal(held(), 0)
})

test("stop forgets the reasons, and one given back or taken afterwards does nothing", async () => {
  const {env, held, locks} = setup({on: false})
  const awake = keepAwake(env)
  const release = awake.hold(DICTATION)
  await settle()
  awake.stop()
  release()
  awake.hold(READ_ALOUD)
  await settle()
  assert.equal(held(), 0)
  assert.equal(locks.length, 1)
  assert.deepEqual(awake.reasons(), [])
})

test("the note about dictation is hidden where the screen cannot be kept on", () => {
  const {env} = setup()
  const here = section(keepAwake(env))
  assert.equal(here.note.hidden, false)
  env.navigator = {}
  assert.equal(section(keepAwake(env)).note.hidden, true)
})

// The settings' checkbox and line, stood in for.
function section(awake) {
  const box = Object.assign(emitter(), {checked: false, disabled: false})
  const line = {textContent: ""}
  const note = {hidden: false}
  const parts = {"[data-keep-on]": box, "[data-keep-on-state]": line, "[data-keep-on-note]": note}
  const hook = Object.assign(Object.create(KeepScreenOnSetting), {
    el: {querySelector: selector => parts[selector]},
    awake
  })
  hook.mounted()
  return {box, line, note, hook}
}

test("the checkbox starts unticked and switches it on and off at once", async () => {
  const {env, held} = setup({on: false})
  const {box, line} = section(keepAwake(env))
  assert.equal(box.checked, false)
  assert.equal(line.textContent, sentence("off"))

  box.checked = true
  box.emit("change")
  await settle()
  assert.equal(held(), 1)
  assert.equal(line.textContent, sentence("held"))

  box.checked = false
  box.emit("change")
  assert.equal(held(), 0)
  assert.equal(line.textContent, sentence("off"))
})

test("the checkbox stays ticked after a refusal, and the line says why", async () => {
  const {env} = setup({refuse: true})
  const {box, line} = section(keepAwake(env))
  await settle()
  assert.equal(box.checked, true)
  assert.equal(line.textContent, sentence("refused"))
})

test("without the API the checkbox is disabled and the line says so", () => {
  const {env} = setup()
  env.navigator = {}
  const {box, line} = section(keepAwake(env))
  assert.equal(box.disabled, true)
  assert.equal(box.checked, false)
  assert.equal(line.textContent, sentence("unsupported"))
})

test("a hook taken away hears no more", async () => {
  const {env} = setup({on: false})
  const awake = keepAwake(env)
  const {box, line, hook} = section(awake)
  hook.destroyed()
  awake.set(true)
  await settle()
  assert.equal(box.count("change"), 0)
  assert.equal(line.textContent, sentence("off"))
})
