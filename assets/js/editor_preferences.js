// Keeps the user's preferences in the editor the same in every browser.
//
// The editor keeps them in the browser, in IndexedDB. The server keeps a
// copy (Joseph.Editor.Preferences), and `createSync` brings the two
// together: before the editor starts, whenever the editor saves one, and
// when the page is looked at again.
//
// `base` is the text the browser and the server last agreed on. Where only
// one of them has changed since, the other takes it. Where both have, or
// where they have never met, `reconcile` puts together what can be, the
// server's value wins where both have one, and the browser's own copy is
// kept on the server.

const SINGLE = ["settings.json", "keybindings.json", "tasks.json"]
const SNIPPET = /^snippets\/[^./\\\x00-\x1f\x7f][^/\\\x00-\x1f\x7f]{0,99}$/

// The same names as Joseph.Editor.Preferences.name?/1.
export const isPreference = name =>
  SINGLE.includes(name) || (SNIPPET.test(name) && /\.(json|code-snippets)$/.test(name))

const isSnippet = name => name.startsWith("snippets/")

// JSON as VS Code writes it: comments and trailing commas are allowed. Each
// becomes spaces, so a place in the result is the same place in the text.
export function plain(text) {
  const blank = part => part.replace(/[^\n]/g, " ")
  return text
    .replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, part => part[0] === "\"" ? part : blank(part))
    .replace(/"(?:\\.|[^"\\])*"|,(?=\s*[}\]])/g, part => part[0] === "\"" ? part : " ")
}

function read(text) {
  if (text == null || plain(text).trim() === "") return {empty: true}
  try {
    return {value: JSON.parse(plain(text))}
  } catch (_error) {
    return {}
  }
}

const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value)
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key)
const indented = value => JSON.stringify(value, null, 2).replace(/\n/g, "\n  ")

// Puts lines after the last member of an object, or before the first of a
// list, and leaves the rest of the text, comments included, as it is.
function insert(text, items, list) {
  const bare = plain(text)
  if (list) {
    const at = bare.indexOf("[") + 1
    const more = /^\s*\]/.test(bare.slice(at)) ? "" : ","
    return `${text.slice(0, at)}\n  ${items.join(",\n  ")}${more}${more ? "" : "\n"}${text.slice(at)}`
  }
  const end = bare.lastIndexOf("}")
  const last = bare.slice(0, end).trimEnd().length
  // A trailing comma reads as a space in `bare`, so look for it in the text.
  const trailing = /^\s*,/.test(uncommented(text).slice(last, end))
  const comma = bare[last - 1] === "{" || trailing ? "" : ","
  return `${text.slice(0, last)}${comma}${text.slice(last, end).trimEnd()}\n  ${items.join(",\n  ")}\n${text.slice(end)}`
}

const uncommented = text =>
  text.replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, part => part[0] === "\"" ? part : part.replace(/[^\n]/g, " "))

// The server's text with what only the browser has added to it, and whether
// anything of the browser's was left out.
export function merge(name, local, remote, base) {
  const [mine, theirs, before] = [read(local), read(remote), read(base)]
  if (theirs.empty) return {text: local, lost: false}
  if (mine.empty) return {text: remote, lost: false}
  const comments = uncommented(local) !== local

  if (name === "keybindings.json" && Array.isArray(mine.value) && Array.isArray(theirs.value)) {
    const old = Array.isArray(before.value) ? before.value : []
    const added = mine.value.filter(item =>
      !theirs.value.some(other => same(item, other)) && !old.some(other => same(item, other)))
    // The last shortcut for a key wins, so the server's stay after these.
    const text = added.length ? insert(remote, added.map(indented), true) : remote
    return {text, lost: comments}
  }

  if (name !== "keybindings.json" && name !== "tasks.json" && isObject(mine.value) && isObject(theirs.value)) {
    const old = isObject(before.value) ? before.value : {}
    const changed = Object.keys(mine.value).filter(key => !has(old, key) || !same(old[key], mine.value[key]))
    const added = changed.filter(key => !has(theirs.value, key))
    const lost = changed.some(key => has(theirs.value, key) && !same(theirs.value[key], mine.value[key]))
    const items = added.map(key => `${JSON.stringify(key)}: ${indented(mine.value[key])}`)
    return {text: items.length ? insert(remote, items, false) : remote, lost: lost || comments}
  }

  return {text: remote, lost: true}
}

// What a file should be, from the browser's text, the server's and the last
// they agreed on, each null for no file: `{text, keep}`. Only a snippet file
// is ever removed because one side has none. The others are never deleted by
// the editor, so one that is missing is a browser that has been emptied.
export function reconcile(name, local, remote, base) {
  const take = text => ({text, keep: false})
  if (local === remote) return take(local)
  if (remote === null) return take(isSnippet(name) && local === base ? null : local)
  if (local === null) return take(isSnippet(name) && remote === base ? null : remote)
  if (local === base) return take(remote)
  if (remote === base) return take(local)
  const {text, lost} = merge(name, local, remote, base)
  return {text, keep: lost}
}

// `store` is the browser's copy: `all()` and `replace(name, from, to)`, which
// is false when the file is no longer `from`. `server` is the server's:
// `all()`, `put(name, text, rev)`, false when it is no longer that version,
// and `keep(name, text)`. `bases` has `load()` and `save(object)`.
export function createSync({store, server, bases}) {
  let queue = Promise.resolve()

  async function once() {
    const [local, remote] = await Promise.all([store.all(), server.all()])
    // An emptied browser has not deleted anything.
    const base = Object.keys(local).length ? bases.load() : {}
    let settled = true

    for (const name of new Set([...Object.keys(local), ...Object.keys(remote)])) {
      const mine = local[name] ?? null
      const theirs = remote[name]?.text ?? null
      try {
        const {text, keep} = reconcile(name, mine, theirs, base[name] ?? null)
        if (keep) await server.keep(name, mine)
        if (text !== theirs && !await server.put(name, text, remote[name]?.rev ?? null)) {
          settled = false
        } else if (text !== mine && !await store.replace(name, mine, text)) {
          settled = false
        } else {
          bases.save({...bases.load(), [name]: text ?? undefined})
        }
      } catch (error) {
        // One file the server does not take must not hold up the others.
        console.warn(`Joseph: ${name} was not shared with your other browsers`, error)
      }
    }
    return settled
  }

  async function run() {
    for (let tries = 0; tries < 4; tries++) if (await once()) return
  }

  // One at a time, and one more for whatever came while one was running.
  let waiting = null
  return function sync() {
    waiting ??= queue = queue.catch(() => {}).then(() => {
      waiting = null
      return run()
    })
    return waiting
  }
}
