// The one script Joseph adds to the editor's page, in place of the tag that
// starts the editor (JosephWeb.EditorProxy.Preferences.page/1). It fetches
// the user's preferences, starts the editor, and then keeps the two in step.
// If anything fails the editor starts all the same, with what the browser has.

import {createSync, isPreference} from "./editor_preferences"

// Names of openvscode-server 1.109.5's own. Check them when it is updated.
const DATABASE = "vscode-web-db"
const STORE = "vscode-userdata-store"
const STORES = [STORE, "vscode-logs-store", "vscode-filehandles-store"]
const FOLDER = "/User/"
const CHANGES = "vscode.indexedDB.vscode-userdata.changes"

const ADDRESS = "/vscode/joseph-preferences"
const BASES = "joseph.editor.preferences"
// How long the editor waits for the preferences before it starts without.
const WAIT = 4000

const done = request => new Promise((resolve, reject) => {
  request.onsuccess = () => resolve(request.result)
  request.onerror = () => reject(request.error)
})

// Opened for each use and closed again, so that the editor can upgrade it.
async function withStore(mode, use) {
  const request = indexedDB.open(DATABASE)
  request.onupgradeneeded = () => STORES.forEach(name => request.result.createObjectStore(name))
  const db = await done(request)
  try {
    const transaction = db.transaction(STORE, mode)
    const finished = new Promise((resolve, reject) => {
      transaction.oncomplete = resolve
      transaction.onabort = transaction.onerror = () => reject(transaction.error)
    })
    const result = await use(transaction.objectStore(STORE))
    await finished
    return result
  } finally {
    db.close()
  }
}

const text = value => value === undefined ? null
  : typeof value === "string" ? value : new TextDecoder("utf-8", {ignoreBOM: true}).decode(value)

const channel = "BroadcastChannel" in window ? new BroadcastChannel(CHANGES) : null

const store = {
  all: () => withStore("readonly", async files => {
    const [keys, values] = await Promise.all([done(files.getAllKeys()), done(files.getAll())])
    return Object.fromEntries(keys
      .map((key, i) => [String(key), values[i]])
      .filter(([key]) => key.startsWith(FOLDER) && isPreference(key.slice(FOLDER.length)))
      .map(([key, value]) => [key.slice(FOLDER.length), text(value)]))
  }),
  replace: async (name, from, to) => {
    const path = FOLDER + name
    const replaced = await withStore("readwrite", async files => {
      if (text(await done(files.get(path))) !== from) return false
      if (to === null) files.delete(path)
      else files.put(new TextEncoder().encode(to), path)
      return true
    })
    // Tells every open editor of this browser, as the editor's own save does.
    if (replaced) channel?.postMessage([{type: to === null ? 2 : 0, resource: {$mid: 1, scheme: "vscode-userdata", path}}])
    return replaced
  },
}

async function ask(method, body) {
  const response = await fetch(ADDRESS, {
    method,
    headers: body && {"content-type": "application/json"},
    body: body && JSON.stringify(body),
  })
  if (response.status === 409) return null
  if (!response.ok) throw new Error(`the server answered ${response.status}`)
  return response.json()
}

const server = {
  all: async () => (await ask("GET")).files,
  put: async (name, text, base) => await ask("PUT", {name, text, base}) !== null,
  keep: (name, text) => ask("POST", {name, text}),
}

const bases = {
  load: () => {
    try {
      return JSON.parse(localStorage.getItem(BASES)) ?? {}
    } catch (_error) {
      return {}
    }
  },
  save: files => {
    try {
      localStorage.setItem(BASES, JSON.stringify(files))
    } catch (_error) {
      // Full. The next start compares the two texts themselves.
      localStorage.removeItem(BASES)
    }
  },
}

const syncing = createSync({store, server, bases})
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
  return import(workbench)
})
