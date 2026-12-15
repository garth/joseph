import {test} from "node:test"
import assert from "node:assert/strict"
import {appState, enrolment} from "../js/phone.js"

test("an app that holds a key is on, with the device the key is for", () => {
  assert.deepEqual(appState({type: "connection", enrolled: true, device: "abc", state: "connected"}), {
    state: "on",
    device: "abc",
  })
})

test("an app with no key is off, whatever else it says", () => {
  assert.deepEqual(appState({type: "connection", enrolled: false, device: "abc"}), {state: "off", device: null})
  assert.deepEqual(appState({type: "connection"}), {state: "off", device: null})
  assert.deepEqual(appState({type: "connection", enrolled: "yes"}), {state: "off", device: null})
})

test("a device that is not text is left out", () => {
  assert.deepEqual(appState({enrolled: true, device: 7}), {state: "on", device: null})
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
