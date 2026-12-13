// Tests for assets/js/android.js, the page's side of the Android app.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test, beforeEach, afterEach} from "node:test"
import assert from "node:assert/strict"
import {
  inApp,
  shareStep,
  withText,
  watchAndroid,
  attachMounted,
  attachDestroyed,
  watchRelease,
  unwatchRelease,
} from "../js/android.js"
import {viewers} from "../js/viewers.js"

const webview =
  "Mozilla/5.0 (Linux; Android 17; Pixel 8 Pro; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/140.0.0.0 Mobile Safari/537.36"

test("the app is known by the words it adds to the browser's name", () => {
  assert.equal(inApp(`${webview} JosephAndroid/0.1.0`), true)
  assert.equal(inApp(webview), false)
  assert.equal(inApp("Mozilla/5.0 (iPhone) Safari/604"), false)
})

test("a page with a message box takes a share", () => {
  assert.equal(shareStep({forms: 1, path: "/"}), "take")
  assert.equal(shareStep({forms: 1, path: "/sessions/abc"}), "take")
})

test("the conversation and the login page wait for a message box", () => {
  assert.equal(shareStep({forms: 0, path: "/"}), "wait")
  assert.equal(shareStep({forms: 0, path: "/login"}), "wait")
  assert.equal(shareStep({forms: 0, path: "/login/link/abc"}), "wait")
})

test("any other page without a message box goes to the conversation", () => {
  assert.equal(shareStep({forms: 0, path: "/settings"}), "home")
  assert.equal(shareStep({forms: 0, path: "/schedules"}), "home")
  assert.equal(shareStep({forms: 0, path: "/loginish"}), "home")
})

test("shared text goes after what the box already holds", () => {
  assert.equal(withText("", "https://example.org"), "https://example.org")
  assert.equal(withText("  \n", " shared "), "shared")
  assert.equal(withText("Look at this:\n", "https://example.org"), "Look at this:\n\nhttps://example.org")
  assert.equal(withText("kept", ""), "kept")
  assert.equal(withText("kept", null), "kept")
})

// The app's end of the bridge, and as much of a page as android.js touches.
let said, app, box, went, fetches

const form = () => {
  const hook = {el: {dataset: {upload: "files", box: "message-box"}}, uploads: []}
  hook.upload = (name, files) => hook.uploads.push({name, files})
  return hook
}

const share = {
  type: "share",
  id: "abc123",
  text: "https://example.org",
  files: [
    {url: "https://joseph.example/.joseph-app/share/abc123/0", name: "one.png", type: "image/png", size: 3},
    {url: "https://joseph.example/.joseph-app/share/abc123/1", name: "gone.pdf", type: "application/pdf", size: 9},
  ],
}

// The app answers and the page's work finishes over several turns.
const settle = () => new Promise(resolve => setTimeout(resolve, 10))
const deliver = message => app.onmessage({data: JSON.stringify(message)})

beforeEach(() => {
  said = []
  went = []
  fetches = []
  app = {postMessage: text => said.push(JSON.parse(text))}
  box = {value: "", events: [], dispatchEvent: event => box.events.push(event.type)}
  globalThis.window = {JosephAndroid: app, location: {pathname: "/", assign: path => went.push(path)}}
  globalThis.document = {getElementById: id => (id === "message-box" ? box : null)}
  globalThis.fetch = async url => {
    fetches.push(url)
    // The app answers 404 for a file it cannot read.
    if (url.endsWith("/1")) return {ok: false}
    return {ok: true, blob: async () => new Blob(["png"])}
  }
})

afterEach(() => {
  delete globalThis.window
  delete globalThis.document
  delete globalThis.fetch
})

test("in a browser, with no app, nothing is said", () => {
  delete globalThis.window.JosephAndroid
  watchAndroid()
  const hook = form()
  attachMounted(hook)
  attachDestroyed(hook)
  assert.deepEqual(said, [])
})

test("the page says hello when it loads and when a message box is drawn", () => {
  watchAndroid()
  const hook = form()
  attachMounted(hook)
  attachDestroyed(hook)
  assert.deepEqual(said, [{type: "hello"}, {type: "hello"}])
})

test("a share's files are uploaded through the message box's form and its text put in the box", async () => {
  watchAndroid()
  const hook = form()
  attachMounted(hook)
  box.value = "See"

  deliver(share)
  await settle()

  assert.deepEqual(fetches, share.files.map(file => file.url))
  // The file the app could not read is left out, and the rest still go.
  assert.equal(hook.uploads.length, 1)
  assert.equal(hook.uploads[0].name, "files")
  assert.deepEqual(hook.uploads[0].files.map(file => [file.name, file.type, file.size]), [["one.png", "image/png", 3]])
  assert.equal(box.value, "See\n\nhttps://example.org")
  assert.deepEqual(box.events, ["input"])
  assert.deepEqual(said.at(-1), {type: "taken", id: "abc123"})
  attachDestroyed(hook)
})

test("a share that arrives before the message box waits for it", async () => {
  watchAndroid()
  deliver(share)
  await settle()
  assert.deepEqual(fetches, [])
  assert.deepEqual(went, [])
  assert.deepEqual(said, [{type: "hello"}])
})

test("a share on a page with no message box goes to the conversation", async () => {
  globalThis.window.location.pathname = "/settings"
  watchAndroid()
  deliver(share)
  await settle()
  assert.deepEqual(went, ["/"])
  assert.deepEqual(fetches, [])
})

test("a share is not said to be taken when its form went while the files were read", async () => {
  watchAndroid()
  const hook = form()
  attachMounted(hook)
  deliver(share)
  attachDestroyed(hook)
  await settle()
  assert.deepEqual(hook.uploads, [])
  assert.equal(said.some(message => message.type === "taken"), false)
})

test("a message that is not JSON is ignored", () => {
  watchAndroid()
  app.onmessage({data: "not json"})
  assert.deepEqual(said, [{type: "hello"}])
})

test("a lost touch: the app is asked to say when the finger lifts, and the page hears it once", () => {
  watchAndroid()
  let lifted = 0
  const callback = () => lifted++
  assert.equal(watchRelease(callback), true)
  assert.deepEqual(said.at(-1), {type: "watch-release"})

  deliver({type: "released"})
  assert.equal(lifted, 1)
  // A second answer for the same watch is not heard.
  deliver({type: "released"})
  assert.equal(lifted, 1)
})

test("a watch the page has given up is not answered", () => {
  watchAndroid()
  let lifted = 0
  const callback = () => lifted++
  watchRelease(callback)
  unwatchRelease(callback)
  deliver({type: "released"})
  assert.equal(lifted, 0)
})

test("in a browser no watch can be made, and the page is told so", () => {
  delete globalThis.window.JosephAndroid
  assert.equal(
    watchRelease(() => {}),
    false
  )
  assert.deepEqual(said, [])
})

test("Back closes the viewer over the page, and is handed back when none is open", () => {
  watchAndroid()
  let closed = 0
  const viewer = {close: () => (closed++, viewers.closed(viewer))}

  viewers.opened(viewer)
  assert.deepEqual(said.at(-1), {type: "viewers", open: true})

  deliver({type: "back"})
  assert.equal(closed, 1)
  assert.deepEqual(said.at(-1), {type: "viewers", open: false})

  // Back again, with nothing open by then: the app goes back a page.
  deliver({type: "back"})
  assert.equal(closed, 1)
  assert.deepEqual(said.at(-1), {type: "back-unhandled"})
})
