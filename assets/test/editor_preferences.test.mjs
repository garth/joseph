// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {createHash} from "node:crypto"
import {test} from "node:test"
import {createSync, isPreference, within} from "../js/editor_preferences.js"

const S = "settings.json"
const A = "snippets/a.json"
const hash = text => createHash("sha256").update(text).digest("hex")
const tick = (ms = 5) => new Promise(resolve => setTimeout(resolve, ms))

test("only the user's own files are shared, and nothing about trust or the window", () => {
  for (const name of [S, "keybindings.json", "tasks.json", "snippets/mine.code-snippets", "snippets/elixir.json", `snippets/${"日".repeat(65)}.json`]) {
    assert.equal(isPreference(name), true, name)
  }
  for (const name of ["globalStorage/state.json", "mcp.json", "store.json", "snippets/", "snippets/.x.json", "snippets/a/b.json", "snippets/a.txt", "../settings.json", `snippets/${"日".repeat(66)}.json`]) {
    assert.equal(isPreference(name), false, name)
  }
})

// A stand-in for Joseph.Editor.Preferences.exchange/3, whose own tests are in
// test/joseph/editor/preferences_test.exs, and as many browsers as a test wants.
function world() {
  const server = {id: "s1", saves: 0, files: {}, kept: [], refuses: {}, asked: []}

  server.exchange = async ({files: sent, store, saves}) => {
    server.asked.push(structuredClone(sent))
    const known = store === server.id && saves <= server.saves
    const [files, refused] = [{}, {}]
    let saved = false
    for (const name of new Set([...Object.keys(sent), ...Object.keys(server.files)])) {
      if (server.refuses[name]) { refused[name] = server.refuses[name]; continue }
      const {text = null, base = null, sent: mine = []} = sent[name] ?? {}
      const here = server.files[name] ?? null
      const rev = here === null ? "gone" : hash(here)
      const take = () => { files[name] = here === null ? {rev: null, text: null} : {rev, text: here} }
      if (text === here) { if (text !== null) files[name] = {rev} }
      else if (base === rev || mine.includes(rev) || (text !== null && here === null && !(known && base))) {
        saved = true
        if (text === null) { server.kept.push(here); delete server.files[name] }
        else { server.files[name] = text; files[name] = {rev: hash(text)} }
      }
      else if (text === null || (here !== null && known && hash(text) === base)) take()
      else { server.kept.push(text); take() }
    }
    if (saved) server.saves++
    return structuredClone({store: server.id, saves: server.saves, files, refused})
  }

  function browser(files = {}, more = {}) {
    const it = {files, note: {}, exchange: server.exchange, timers: []}
    const store = {
      read: async () => structuredClone({files: it.files, note: it.note}),
      write: async change => {
        const next = change(structuredClone({files: it.files, note: it.note}))
        for (const [name, text] of Object.entries(next.files)) {
          if (text === null) delete it.files[name]
          else it.files[name] = text
        }
        it.note = JSON.parse(JSON.stringify(next.note))
      },
    }
    it.tab = () => createSync({
      store,
      exchange: body => it.exchange(body),
      rev: async text => hash(text),
      later: (run, ms) => it.timers.push({run, ms}),
      ...more,
    })
    it.sync = it.tab()
    return it
  }
  return {server, browser}
}

test("the first browser's files go up, and edits and deletions reach the next one", async () => {
  const {server, browser} = world()
  const [one, two] = [browser({[S]: "1", [A]: "{}"}), browser()]
  await one.sync()
  await two.sync()
  assert.deepEqual(two.files, one.files)

  two.files[S] = "2"
  delete two.files[A]
  await two.sync()
  await one.sync()
  assert.deepEqual(one.files, {[S]: "2"})
  assert.deepEqual(server.files, {[S]: "2"})
  assert.deepEqual(one.note, {store: "s1", saves: 2, files: {[S]: {base: hash("2")}}})
})

test("a browser with its own takes the server's, whatever is in them", async () => {
  const {server, browser} = world()
  server.files[S] = `{"a":1}`
  const one = browser({[S]: "// only a note"})
  await one.sync()
  assert.equal(one.files[S], `{"a":1}`)
  assert.deepEqual(server.kept, ["// only a note"])
})

test("a store that was lost is filled again, and nothing is removed here", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1", [A]: "{}"})
  await one.sync()
  Object.assign(server, {id: "s2", saves: 0, files: {}})
  await one.sync()
  assert.deepEqual(one.files, {[S]: "1", [A]: "{}"})
  assert.deepEqual(server.files, one.files)
})

test("a file refused by a new store is not taken for one deleted there", async t => {
  t.mock.method(console, "warn", () => {})
  const {server, browser} = world()
  const one = browser({[A]: "{}", [S]: "1"})
  await one.sync()
  Object.assign(server, {id: "s2", saves: 0, files: {}, refuses: {[A]: "too_much"}})
  await one.sync()
  assert.deepEqual(server.files, {[S]: "1"}, "the others go on")
  server.refuses = {}
  await one.sync()
  assert.equal(one.files[A], "{}")
  assert.equal(server.files[A], "{}")
})

test("a browser that was emptied, with its note, deletes nothing", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1", [A]: "{}"})
  await one.sync()
  one.files = {}
  one.note = {}
  await one.sync()
  assert.deepEqual(one.files, {[S]: "1", [A]: "{}"})
  assert.deepEqual(server.files, one.files)
})

test("a save made while the server is asked is not overwritten, and goes up next", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1"})
  await one.sync()
  one.exchange = async body => {
    one.exchange = server.exchange
    const answer = await server.exchange(body)
    one.files[S] = "3"
    return answer
  }
  one.files[S] = "2"
  await one.sync()
  assert.equal(one.files[S], "3")
  assert.equal(server.files[S], "3")
  assert.deepEqual(server.kept, [])
})

test("a save made while the server answers with another browser's is kept, not lost", async () => {
  const {server, browser} = world()
  const [one, two] = [browser({[S]: "1"}), browser()]
  await one.sync()
  await two.sync()
  two.files[S] = "2"
  await two.sync()
  one.exchange = async body => {
    one.exchange = server.exchange
    const answer = await server.exchange(body)
    one.files[S] = "3"
    return answer
  }
  await one.sync()
  assert.equal(one.files[S], "2")
  assert.deepEqual(server.kept, ["3"])
})

test("another tab that has taken a newer file is not undone by one that is behind", async () => {
  const {server, browser} = world()
  const [one, two] = [browser({[S]: "old"}), browser()]
  await one.sync()
  await two.sync()
  two.files[S] = "new"
  await two.sync()
  // This tab has read "old" when the other one brings "new".
  const other = one.tab()
  one.exchange = async body => {
    one.exchange = server.exchange
    await other()
    return server.exchange(body)
  }
  await one.sync()
  assert.equal(one.files[S], "new")
  assert.equal(server.files[S], "new")
})

test("an edit after an answer that was lost follows from what was sent", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "0", [A]: "x"})
  await one.sync()
  one.exchange = async body => { await server.exchange(body); throw new Error("lost") }
  one.files[S] = "1"
  delete one.files[A]
  await assert.rejects(one.sync())
  one.exchange = server.exchange
  Object.assign(one.files, {[S]: "2", [A]: "y"})
  await one.sync()
  assert.deepEqual(one.files, {[S]: "2", [A]: "y"})
  assert.deepEqual(server.files, one.files)
  assert.deepEqual(one.note.files, {[S]: {base: hash("2")}, [A]: {base: hash("y")}})
})

test("a file that is too large or not text is left alone on both sides", async t => {
  t.mock.method(console, "warn", () => {})
  const {server, browser} = world()
  const names = [1, 2, 3, 4, 5].map(n => `snippets/${n}.json`)
  Object.assign(server.files, {[A]: "theirs", "tasks.json": "theirs"})
  const files = {[A]: undefined, "tasks.json": "é".repeat(500_001), [S]: "1"}
  for (const name of names) files[name] = "a".repeat(900_000)
  const one = browser({...files})
  await one.sync()
  assert.deepEqual(one.files, files)
  assert.deepEqual(Object.keys(server.asked[0]), [S, ...names.slice(0, 4)])
  assert.equal(server.files[A], "theirs")
  assert.equal(server.files["tasks.json"], "theirs")
})

test("files that grow too much as JSON are left alone, and the others go on", async t => {
  t.mock.method(console, "warn", () => {})
  const {server, browser} = world()
  const names = [1, 2, 3].map(n => `snippets/${n}.json`)
  const files = {[S]: "1", "snippets/z.json": "{}"}
  for (const name of names) files[name] = "\u0001".repeat(1_000_000)
  const one = browser({...files})
  await one.sync()
  assert.deepEqual(one.files, files)
  assert.deepEqual(Object.keys(server.files).sort(), [S, names[0], "snippets/z.json"])
  assert.ok(JSON.stringify({files: server.asked[0]}).length < 10_000_000)
})

test("ordinary text within the limits is all sent, however many quotes are in it", async () => {
  const {server, browser} = world()
  const files = {}
  for (const n of [1, 2, 3, 4]) files[`snippets/${n}.json`] = `"\n`.repeat(500_000)
  await browser({...files}).sync()
  assert.deepEqual(server.files, files)
})

test("one that fails is tried again by itself, less and less often", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1"})
  one.exchange = async () => { throw new Error("offline") }
  await assert.rejects(one.sync())
  await assert.rejects(one.sync())
  assert.deepEqual(one.timers.map(({ms}) => ms), [5000], "one timer at a time")
  for (let n = 0; n < 8; n++) { one.timers.at(-1).run(); await tick() }
  assert.ok(one.timers.at(-1).ms <= 300_000)
  assert.ok(one.timers.at(-1).ms > one.timers[1].ms)
  one.exchange = server.exchange
  one.timers.at(-1).run()
  await tick()
  assert.equal(server.files[S], "1")
  one.exchange = async () => { throw new Error("offline") }
  await assert.rejects(one.sync())
  assert.equal(one.timers.at(-1).ms, 5000, "and starts from the beginning after one that worked")
})

test("one that hangs ends, and those behind it run", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1"})
  one.exchange = () => within(20, new Promise(() => {}))
  const hung = assert.rejects(one.sync(), /too long/)
  await tick()
  one.exchange = server.exchange
  const next = one.sync()
  await hung
  await next
  assert.equal(server.files[S], "1")
})

test("many saves at once make one more exchange, not one each", async () => {
  const {server, browser} = world()
  const one = browser({[S]: "1"})
  const first = one.sync()
  await tick(0)
  const rest = [one.sync(), one.sync(), one.sync()]
  await Promise.all([first, ...rest])
  assert.ok(server.asked.length <= 2)
})
