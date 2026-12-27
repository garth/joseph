// Keeps the user's preferences in the editor the same in every browser.
//
// The editor keeps them in the browser, in IndexedDB. The server has the
// copy that counts (Joseph.Editor.Preferences). `createSync` sends it what
// this browser has and what each file was based on, and makes this browser's
// files what the server answers: before the editor starts, whenever the
// editor saves one, and when the page is looked at again. The server decides
// who wins and keeps the file that loses, so nothing here compares or merges.
//
// Beside the files, in the same IndexedDB store, is a note of what was agreed:
// `{store, saves, files: {name: {base, sent}}}`. `base` is the version of a
// file the server last gave or took, and `sent` those sent since with no
// answer. The note is changed in one transaction with the files, so a second
// tab never sees one without the other, and a browser that loses its files
// loses the note as well and is not taken to have deleted them.

const SINGLE = ["settings.json", "keybindings.json", "tasks.json"]
const SNIPPET = /^snippets\/[^./\\\x00-\x1f\x7f][^/\\\x00-\x1f\x7f]*\.(json|code-snippets)$/

const size = text => new TextEncoder().encode(text).length

// The same names as Joseph.Editor.Preferences.name?/1, and its limits.
export const isPreference = name =>
  SINGLE.includes(name) || (SNIPPET.test(name) && size(name) - "snippets/".length <= 200)
const MAX_FILE = 1_000_000
const MAX_TOTAL = 4_000_000
// The most the files may take as JSON, where a quote takes two bytes and a
// control character six. It has room for MAX_TOTAL of any ordinary text, and
// is below what the server takes, and nginx as NixOS sets it up (10 MB).
const MAX_JSON = 9_000_000

// How the server names the version of a file that is not there.
const GONE = "gone"
const MAX_SENT = 20

const FIRST_RETRY = 5_000
const LAST_RETRY = 5 * 60_000

// Rejects when `promise` takes longer than `ms`.
export function within(ms, promise) {
  let timer
  const late = new Promise((_resolve, reject) => {
    timer = setTimeout(() => reject(new Error("it took too long")), ms)
  })
  return Promise.race([promise, late]).finally(() => clearTimeout(timer))
}

// What this browser tells the server, and the names it leaves out: a file
// that is too large, or that is not text (undefined). One left out stays as it
// is on both sides, and does not keep the others from being shared.
function describe(files, agreed) {
  const names = [...new Set([...Object.keys(files), ...Object.keys(agreed)])]
    .sort((a, b) => SINGLE.includes(b) - SINGLE.includes(a) || (a < b ? -1 : 1))
  const request = {}
  const left = new Set()
  let total = 0
  let json = 0
  for (const name of names) {
    const text = name in files ? files[name] : null
    const bytes = text ? size(text) : 0
    if (text === undefined || bytes > MAX_FILE || total + bytes > MAX_TOTAL) {
      left.add(name)
      continue
    }
    const file = {text, base: agreed[name]?.base ?? null, sent: agreed[name]?.sent ?? []}
    const written = size(JSON.stringify({[name]: file}))
    if (json + written > MAX_JSON) {
      left.add(name)
      continue
    }
    total += bytes
    json += written
    request[name] = file
  }
  return {request, left}
}

// `store` is the browser's copy: `read()` gives `{files, note}`, and
// `write(change)` calls `change({files, note})` in one transaction and stores
// the `{files, note}` it returns, where a file of null is removed.
// `exchange(body)` asks the server. `rev(text)` is the server's name for a
// version, or null in a browser that cannot work it out. `alone(run)` runs
// one tab's exchange at a time. `later(run, ms)` is setTimeout.
export function createSync({store, exchange, rev, alone = run => run(), later = setTimeout}) {
  // Says what is about to be sent. When the answer is lost the server may
  // still have taken it, and what is saved here next comes from that.
  async function noteSent(request) {
    const sending = {}
    for (const [name, file] of Object.entries(request)) {
      const version = file.text === null ? GONE : await rev(file.text)
      if (version && version !== file.base && !file.sent.includes(version)) sending[name] = version
    }
    if (Object.keys(sending).length === 0) return
    await store.write(({note}) => {
      const files = {...note.files}
      for (const [name, version] of Object.entries(sending)) {
        files[name] = {...files[name], sent: [...files[name]?.sent ?? [], version].slice(-MAX_SENT)}
      }
      return {files: {}, note: {...note, files}}
    })
  }

  // Whether this browser and the server now agree. They do not when a file
  // was saved here while the server was asked.
  async function once() {
    const {files, note} = await store.read()
    const {request, left} = describe(files, note.files ?? {})
    if (left.size) console.warn("Joseph: too large to share with your other browsers:", ...left)
    await noteSent(request)
    const answer = await exchange({files: request, store: note.store, saves: note.saves})

    let agree = true
    await store.write(({files: now, note}) => {
      const changes = {}
      const agreed = {...note.files}
      const known = note.store === answer.store && note.saves <= answer.saves
      // With another store, or an older copy of this one, a version agreed
      // before no longer says that the file was there.
      if (!known) {
        for (const [name, {base, sent = []}] of Object.entries(agreed)) {
          agreed[name] = {sent: base ? [...sent, base].slice(-MAX_SENT) : sent}
        }
      }

      for (const name of new Set([...Object.keys(request), ...Object.keys(answer.files)])) {
        if (left.has(name) || name in answer.refused) continue
        const file = answer.files[name]
        const takes = file !== undefined && "text" in file
        const same = (name in now ? now[name] : null) === (request[name]?.text ?? null)
        if (!same) agree = false
        // It is based on what it was, and the server judges it next time.
        if (!same && takes) continue
        if (takes) changes[name] = file.text
        if (file?.rev) agreed[name] = {base: file.rev}
        else delete agreed[name]
      }
      return {files: changes, note: {store: answer.store, saves: answer.saves, files: agreed}}
    })
    if (Object.keys(answer.refused).length) {
      console.warn("Joseph: the server did not take some preferences", answer.refused)
    }
    return agree
  }

  async function run() {
    for (let tries = 0; tries < 4; tries++) if (await alone(once)) return
    throw new Error("they kept changing")
  }

  let wait = FIRST_RETRY
  let retrying = false
  function retry() {
    if (retrying) return
    retrying = true
    later(() => {
      retrying = false
      sync().catch(() => {})
    }, wait)
    wait = Math.min(wait * 2, LAST_RETRY)
  }

  // One at a time, and one more for whatever came while one was running.
  // One that fails is tried again by itself.
  let queue = Promise.resolve()
  let waiting = null
  function sync() {
    waiting ??= queue = queue.catch(() => {}).then(async () => {
      waiting = null
      try {
        await run()
        wait = FIRST_RETRY
      } catch (error) {
        retry()
        throw error
      }
    })
    return waiting
  }
  return sync
}
