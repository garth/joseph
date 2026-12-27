// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {createSync, isPreference, merge, plain, reconcile} from "../js/editor_preferences.js"

const S = "settings.json"
const value = text => JSON.parse(plain(text))

test("only the user's own files are shared, and nothing about trust or the window", () => {
  for (const name of [S, "keybindings.json", "tasks.json", "snippets/mine.code-snippets", "snippets/elixir.json"]) {
    assert.equal(isPreference(name), true, name)
  }
  for (const name of ["globalStorage/state.json", "mcp.json", "snippets/", "snippets/.x.json", "snippets/a/b.json", "snippets/a.txt", "../settings.json"]) {
    assert.equal(isPreference(name), false, name)
  }
})

test("comments and trailing commas are read as VS Code reads them", () => {
  assert.deepEqual(value(`{ // one\n "a": "//no, }", /* two */ "b": [1, 2,],\n}`), {a: "//no, }", b: [1, 2]})
})

test("whichever side changed since they agreed is taken", () => {
  assert.deepEqual(reconcile(S, "old", "new", "old"), {text: "new", keep: false})
  assert.deepEqual(reconcile(S, "new", "old", "old"), {text: "new", keep: false})
  assert.deepEqual(reconcile(S, "x", "x", null), {text: "x", keep: false})
})

test("a side with no file takes the other's", () => {
  assert.deepEqual(reconcile(S, "mine", null, null), {text: "mine", keep: false})
  assert.deepEqual(reconcile(S, null, "theirs", null), {text: "theirs", keep: false})
  assert.deepEqual(reconcile(S, "mine", null, "mine"), {text: "mine", keep: false}, "a lost folder is filled again")
  assert.deepEqual(reconcile(S, null, "theirs", "theirs"), {text: "theirs", keep: false}, "settings are never deleted")
})

test("a snippet file deleted on one side goes from the other, unless that has changed it", () => {
  const name = "snippets/a.json"
  assert.equal(reconcile(name, null, "{}", "{}").text, null)
  assert.equal(reconcile(name, "{}", null, "{}").text, null)
  assert.equal(reconcile(name, null, `{"new":1}`, "{}").text, `{"new":1}`)
})

test("two browsers' settings are put together, and the server's win", () => {
  const remote = `{\n  // theirs\n  "font": 21,\n  "theme": "Dark" // last\n}\n`
  const {text, keep} = reconcile(S, `{"font": 17, "wrap": {"on": true}}`, remote, null)
  assert.deepEqual(value(text), {font: 21, theme: "Dark", wrap: {on: true}})
  assert.match(text, /\/\/ theirs/)
  assert.match(text, /\/\/ last/)
  assert.equal(keep, true, "the 17 is kept aside")
  assert.equal(reconcile(S, `{"wrap": 1}`, remote, null).keep, false, "nothing was left out")
})

test("settings are added wherever the text ends", () => {
  for (const remote of ["{}", "{\n}", `{"a":1}`, `{"a":1,}`, `{"a":1, // c\n}`, `{"a":1 /* , */ }`, `{ // only a comment\n}`]) {
    const {text} = merge(S, `{"b":2}`, remote, null)
    assert.deepEqual(value(text), {...value(remote), b: 2}, remote)
  }
  assert.equal(merge(S, `{"b":2}`, "", null).text, `{"b":2}`)
})

test("a setting removed on another device does not come back", () => {
  const {text} = reconcile(S, `{"a":1,"gone":1,"c":3}`, `{"a":2}`, `{"a":1,"gone":1}`)
  assert.deepEqual(value(text), {a: 2, c: 3})
})

test("shortcuts are added ahead of the server's, whose last word counts", () => {
  const mine = `[{"key":"ctrl+j","command":"a"},{"key":"ctrl+k","command":"b"}]`
  for (const [remote, expected] of [
    [`// Mine [1]\n[\n  {"key":"ctrl+j","command":"z"}\n]`, ["a", "b", "z"]],
    [`[]`, ["a", "b"]],
    [`[{"key":"ctrl+k","command":"b"},]`, ["a", "b"]],
  ]) {
    assert.deepEqual(value(merge("keybindings.json", mine, remote, null).text).map(k => k.command), expected)
  }
})

test("what cannot be read is kept aside and not guessed at", () => {
  assert.deepEqual(merge(S, "{broken", "{}", null), {text: "{}", lost: true})
  assert.deepEqual(merge("tasks.json", `{"tasks":[1]}`, `{"tasks":[2]}`, null), {text: `{"tasks":[2]}`, lost: true})
})

// One server and as many browsers as a test wants.
function world() {
  const files = {}
  let rev = 0
  const kept = []
  const server = {
    all: async () => structuredClone(files),
    put: async (name, text, base) => {
      if ((files[name]?.rev ?? null) !== base) return false
      if (text === null) delete files[name]
      else files[name] = {text, rev: `r${++rev}`}
      return true
    },
    keep: async (name, text) => { kept.push([name, text]) },
  }
  const browser = local => {
    let saved = {}
    const store = {
      all: async () => ({...local}),
      replace: async (name, from, to) => {
        if ((local[name] ?? null) !== from) return false
        if (to === null) delete local[name]
        else local[name] = to
        return true
      },
    }
    const bases = {load: () => saved, save: next => { saved = JSON.parse(JSON.stringify(next)) }}
    return {local, store, sync: createSync({store, server, bases})}
  }
  return {files, kept, server, browser}
}

test("the first browser's preferences go up and the next one gets them", async () => {
  const {files, kept, browser} = world()
  const [one, two] = [browser({[S]: `{"a":1}`, "snippets/x.json": "{}"}), browser({})]
  await one.sync()
  await two.sync()
  assert.deepEqual(two.local, one.local)

  two.local[S] = `{"a":2}`
  delete two.local["snippets/x.json"]
  await two.sync()
  await one.sync()
  assert.deepEqual(one.local, {[S]: `{"a":2}`})
  assert.deepEqual(Object.keys(files), [S])
  assert.deepEqual(kept, [])
})

test("a browser with its own is added to them, once, and its copy kept", async () => {
  const {files, kept, browser} = world()
  const [one, two] = [browser({[S]: `{"a":1}`}), browser({[S]: `{"a":9,"b":2}`})]
  await one.sync()
  await two.sync()
  await one.sync()
  await two.sync()
  assert.deepEqual(value(files[S].text), {a: 1, b: 2})
  assert.equal(one.local[S], files[S].text)
  assert.equal(two.local[S], files[S].text)
  assert.deepEqual(kept, [[S, `{"a":9,"b":2}`]])
})

test("a browser that was emptied deletes nothing", async () => {
  const {files, browser} = world()
  const one = browser({"snippets/x.json": "{}"})
  await one.sync()
  delete one.local["snippets/x.json"]
  await one.sync()
  assert.deepEqual(one.local, {"snippets/x.json": "{}"})
  assert.equal(files["snippets/x.json"].text, "{}")
})

test("a save made while the two are compared is not overwritten", async () => {
  const {files, server, browser} = world()
  const one = browser({[S]: `{"a":1}`})
  await one.sync()
  await server.put(S, `{"a":1,"b":1}`, files[S].rev)
  const all = server.all
  server.all = async () => { server.all = all; const seen = await all(); one.local[S] = `{"a":1,"c":1}`; return seen }
  await one.sync()
  assert.deepEqual(value(files[S].text), {a: 1, b: 1, c: 1})
  assert.equal(one.local[S], files[S].text)
})

test("a file the server refuses does not hold up the others", async t => {
  t.mock.method(console, "warn", () => {})
  const {files, server, browser} = world()
  const put = server.put
  server.put = async (name, ...rest) => { if (name === S) throw new Error("no"); return put(name, ...rest) }
  const one = browser({[S]: "{}", "tasks.json": "{}"})
  await one.sync()
  assert.deepEqual(Object.keys(files), ["tasks.json"])
  assert.equal(one.local[S], "{}")
})
