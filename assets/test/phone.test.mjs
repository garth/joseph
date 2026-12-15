import {test} from "node:test"
import assert from "node:assert/strict"
import {appState, enrolment} from "../js/phone.js"

test("an app that holds a key is on, with the device the key is for", () => {
  assert.deepEqual(appState({type: "connection", enrolled: true, device: "abc", state: "connected"}), {
    state: "on",
    device: "abc",
    notifications: null,
    location: null,
  })
})

test("how letting Joseph ask where the phone is stands is passed on", () => {
  assert.equal(appState({enrolled: true, device: "abc", location: "on"}).location, "on")
  assert.equal(appState({enrolled: true, device: "abc", location: "background"}).location, "background")
  assert.equal(appState({enrolled: true, device: "abc", location: true}).location, null)
})

test("what Android says about notifications is passed on when the app says it", () => {
  assert.equal(appState({enrolled: true, device: "abc", notifications: true}).notifications, true)
  assert.equal(appState({enrolled: true, device: "abc", notifications: false}).notifications, false)
  assert.equal(appState({enrolled: true, device: "abc", notifications: "yes"}).notifications, null)
})

test("an app with no key is off, whatever else it says", () => {
  const off = {state: "off", device: null, notifications: null, location: null}
  assert.deepEqual(appState({type: "connection", enrolled: false, device: "abc"}), off)
  assert.deepEqual(appState({type: "connection"}), off)
  assert.deepEqual(appState({type: "connection", enrolled: "yes"}), off)
})

test("a device that is not text is left out", () => {
  assert.deepEqual(appState({enrolled: true, device: 7}), {
    state: "on",
    device: null,
    notifications: null,
    location: null,
  })
})

test("a key is passed on with the app's version", () => {
  assert.deepEqual(enrolment({type: "app-key", public_key: "MFkw", app: "0.2.0"}), {public_key: "MFkw", app: "0.2.0"})
  assert.deepEqual(enrolment({type: "app-key", public_key: "MFkw"}), {public_key: "MFkw", app: null})
})

test("an answer with no key is not an enrolment", () => {
  assert.equal(enrolment({type: "app-key"}), null)
  assert.equal(enrolment({type: "app-key", public_key: ""}), null)
  assert.equal(enrolment({type: "app-key", public_key: 12}), null)
})
