// The one script Joseph adds to the editor's page, in place of the tag that
// starts the editor (JosephWeb.EditorProxy.Preferences.page/1). It fetches
// the user's preferences, starts the editor, and then keeps the two in step.
// If anything fails the editor starts all the same, with what the browser has.

import {createSync, isPreference, within} from "./editor_preferences"

// Names of openvscode-server 1.109.5's own. Check them when it is updated.
const DATABASE = "vscode-web-db"
const STORE = "vscode-userdata-store"
const STORES = [STORE, "vscode-logs-store", "vscode-filehandles-store"]
const FOLDER = "/User/"
const CHANGES = "vscode.indexedDB.vscode-userdata.changes"

const ADDRESS = "/vscode/joseph-preferences"
// Where the note of what was agreed is, beside the folder of the files.
const NOTE = "/joseph-preferences"
// How long the editor waits for the preferences before it starts without.
const WAIT = 4000
// How long each step may take. One that hangs would hold up all that follow.
const STORE_LIMIT = 5000
const SERVER_LIMIT = 15000
const TURN_LIMIT = 30000

const done = request => new Promise((resolve, reject) => {
  request.onsuccess = () => resolve(request.result)
  request.onerror = () => reject(request.error)
})

// Opened for each use and closed again, so that the editor can upgrade it.
async function open() {
  const request = indexedDB.open(DATABASE)
  request.onupgradeneeded = () => STORES.forEach(name => request.result.createObjectStore(name))
  return done(request)
}

async function withStore(mode, use) {
  const db = await open()
  try {
    const transaction = db.transaction(STORE, mode)
    const finished = new Promise((resolve, reject) => {
      transaction.oncomplete = resolve
      transaction.onabort = transaction.onerror = () => reject(transaction.error)
    })
    const [result] = await Promise.all([use(transaction.objectStore(STORE)), finished])
    return result
  } finally {
    db.close()
  }
}

// Undefined for what is not text, which is left alone.
function text(value) {
  try {
    const bytes = typeof value === "string" ? new TextEncoder().encode(value) : value
    return new TextDecoder("utf-8", {fatal: true, ignoreBOM: true}).decode(bytes)
  } catch (_error) {
    return undefined
  }
}

function parse(value) {
  try {
    return JSON.parse(value) ?? {}
  } catch (_error) {
    return {}
  }
}

async function contents(files) {
  const [keys, values] = await Promise.all([done(files.getAllKeys()), done(files.getAll())])
  const all = keys.map((key, i) => [String(key), values[i]])
  return {
    files: Object.fromEntries(all
      .filter(([key]) => key.startsWith(FOLDER) && isPreference(key.slice(FOLDER.length)))
      .map(([key, value]) => [key.slice(FOLDER.length), text(value)])),
    note: parse(all.find(([key]) => key === NOTE)?.[1]),
  }
}

const channel = "BroadcastChannel" in window ? new BroadcastChannel(CHANGES) : null

const store = {
  read: () => within(STORE_LIMIT, withStore("readonly", contents)),
  write: async change => {
    const changed = await within(STORE_LIMIT, withStore("readwrite", async files => {
      const next = change(await contents(files))
      for (const [name, value] of Object.entries(next.files)) {
        if (value === null) files.delete(FOLDER + name)
        else files.put(new TextEncoder().encode(value), FOLDER + name)
      }
      files.put(JSON.stringify(next.note), NOTE)
      return next.files
    }))
    // Tells every open editor of this browser, as the editor's own save does.
    const changes = Object.entries(changed).map(([name, value]) =>
      ({type: value === null ? 2 : 0, resource: {$mid: 1, scheme: "vscode-userdata", path: FOLDER + name}}))
    if (changes.length) channel?.postMessage(changes)
  },
}

async function exchange(body) {
  const response = await fetch(ADDRESS, {
    method: "POST",
    headers: {"content-type": "application/json"},
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(SERVER_LIMIT),
  })
  if (!response.ok) throw new Error(`the server answered ${response.status}`)
  return response.json()
}

// SHA-256 in hex, as the server names a version. Browsers have it, and the
// locks below, only over HTTPS and on localhost. Without them two tabs, or an
// answer that is lost, can cost this browser's file its turn, and the server
// then keeps it aside.
async function rev(value) {
  if (!globalThis.crypto?.subtle) return null
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))
  return Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, "0")).join("")
}

const alone = run => navigator.locks
  ? navigator.locks.request("joseph.editor.preferences", {signal: AbortSignal.timeout(TURN_LIMIT)}, run)
  : run()

const syncing = createSync({store, exchange, rev, alone, later: (run, ms) => setTimeout(run, ms)})
const sync = () => syncing().catch(error =>
  console.warn("Joseph: the editor's preferences were not shared with your other browsers", error))

const workbench = document.querySelector("script[data-workbench]").dataset.workbench

Promise.race([sync(), new Promise(resolve => setTimeout(resolve, WAIT))]).then(() => {
  channel?.addEventListener("message", ({data}) => {
    const saved = Array.isArray(data) && data.some(change =>
      change?.resource?.path?.startsWith(FOLDER) && isPreference(change.resource.path.slice(FOLDER.length)))
    if (saved) sync()
  })
  // Another device may have changed them while this page was not looked at.
  let last = Date.now()
  const again = () => {
    if (document.visibilityState !== "visible" || Date.now() - last < 2000) return
    last = Date.now()
    sync()
  }
  document.addEventListener("visibilitychange", again)
  window.addEventListener("focus", again)
  window.addEventListener("online", sync)
  return import(workbench)
})
