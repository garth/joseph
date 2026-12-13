// Asks the browser to keep the screen awake while Joseph is open, with the
// Screen Wake Lock API.
//
// The browser drops the lock whenever the page is hidden (another tab, the
// app switcher, a locked phone), so it is asked for again when the page is
// shown. A page that is only reconnecting keeps its lock, because the page
// itself stays loaded; the lock is taken once at load and not tied to the
// LiveView socket.
//
// Everything fails quietly: a browser without the API, a refusal (low
// battery, power saver, no permission) and a lock the system takes back are
// logged at debug level and never shown to the user. Called once from
// app.js, so every page of the app is covered.

// `env` is for tests: `{navigator, document, window, log}`.
export function keepAwake(env = {}) {
  const nav = env.navigator ?? globalThis.navigator
  const doc = env.document ?? globalThis.document
  const win = env.window ?? globalThis.window
  const log = env.log ?? ((...args) => console.debug(...args))

  if (!nav?.wakeLock?.request || !doc || !win) {
    log("Wake lock: not supported here")
    return {supported: false, stop() {}}
  }

  let sentinel = null
  let pending = false
  let stopped = false

  const visible = () => doc.visibilityState === "visible"

  const acquire = async () => {
    if (stopped || pending || sentinel || !visible()) return
    pending = true
    try {
      const lock = await nav.wakeLock.request("screen")
      if (stopped || !visible()) {
        // The page was hidden or stopped while the request was out.
        await lock.release().catch(() => {})
        return
      }
      sentinel = lock
      lock.addEventListener("release", () => {
        if (sentinel === lock) sentinel = null
        log("Wake lock: released")
      })
    } catch (error) {
      log("Wake lock: not granted", error?.name ?? error)
    } finally {
      pending = false
    }
  }

  const onChange = () => { if (visible()) acquire() }

  doc.addEventListener("visibilitychange", onChange)
  win.addEventListener("pageshow", onChange)
  acquire()

  return {
    supported: true,
    stop() {
      stopped = true
      doc.removeEventListener("visibilitychange", onChange)
      win.removeEventListener("pageshow", onChange)
      const lock = sentinel
      sentinel = null
      if (lock) lock.release().catch(() => {})
    }
  }
}
