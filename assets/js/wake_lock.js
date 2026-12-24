// Keeps the screen on while Joseph is in front, with the Screen Wake Lock
// API, on a device where that is switched on in the settings. It is off
// until somebody switches it on, and then the device's own screen timeout
// applies.
//
// The choice belongs to the device, so it is kept in this browser's
// localStorage (the Android app's WebView has its own). Another tab that
// changes it is followed.
//
// The lock is let go when the page is hidden (another tab, the app
// switcher, leaving the app, a locked phone) and asked for again when the
// page is shown. A page that is only reconnecting keeps its lock, because
// the page itself stays loaded: it is not tied to the LiveView socket.
//
// A browser may refuse the lock or take it back, as in battery saver.
// Nothing is thrown and nothing is retried in a loop: the settings say
// what happened, and it is asked for again when the page is next shown, or
// when the setting is switched off and on.

export const STORAGE_KEY = "joseph:keep-screen-on"

// Where things stand, for the settings: "unsupported", "off" (not chosen),
// "held", "waiting" (chosen, and the page is hidden or the answer is not in
// yet), "refused" (the request was turned down) or "released" (the browser
// took the lock back from a page on screen).
// `env` is for tests: `{navigator, document, window, storage, log}`.
export function keepAwake(env = {}) {
  const nav = env.navigator ?? globalThis.navigator
  const doc = env.document ?? globalThis.document
  const win = env.window ?? globalThis.window
  const log = env.log ?? ((...args) => console.debug(...args))
  const supported = !!(nav?.wakeLock?.request && doc && win)

  // Reading localStorage can itself throw where storage is blocked.
  const storage = () => env.storage ?? win?.localStorage

  const stored = () => {
    try {
      return storage().getItem(STORAGE_KEY) === "1"
    } catch (_error) {
      return false
    }
  }

  const store = on => {
    try {
      if (on) storage().setItem(STORAGE_KEY, "1")
      else storage().removeItem(STORAGE_KEY)
    } catch (_error) {
      log("Wake lock: the choice could not be stored")
    }
  }

  let enabled = supported && stored()
  let state = !supported ? "unsupported" : enabled ? "waiting" : "off"
  let sentinel = null
  let pending = false
  // Whether the page was hidden while the request now out was waiting.
  let interrupted = false
  let stopped = false
  const subscribers = new Set()

  const visible = () => doc.visibilityState === "visible"
  const wanted = () => enabled && !stopped && visible()

  const become = next => {
    if (next === state) return
    state = next
    for (const callback of [...subscribers]) callback(state)
  }

  const letGo = () => {
    const lock = sentinel
    sentinel = null
    if (lock) lock.release().catch(() => {})
  }

  const acquire = async () => {
    if (!wanted() || pending || sentinel) return
    pending = true
    interrupted = false
    let again = false
    become("waiting")
    try {
      const lock = await nav.wakeLock.request("screen")
      if (!wanted() || lock.released) {
        // Switched off, hidden or stopped while the request was out.
        again = interrupted
        await lock.release().catch(() => {})
      } else {
        sentinel = lock
        lock.addEventListener("release", () => {
          // Our own releases have already forgotten the lock.
          if (sentinel !== lock) return
          sentinel = null
          log("Wake lock: released by the browser")
          become(visible() ? "released" : "waiting")
        })
        become("held")
      }
    } catch (error) {
      log("Wake lock: not granted", error?.name ?? error)
      // A page that was hidden meanwhile is refused for that alone.
      again = interrupted
      if (wanted() && !interrupted) become("refused")
    } finally {
      pending = false
    }
    if (again) acquire()
  }

  // Brings the lock into line with the choice and whether the page shows.
  const apply = () => {
    if (wanted()) return acquire()
    if (pending) interrupted = true
    letGo()
    become(enabled ? "waiting" : "off")
  }

  const onStorage = event => {
    if (event.key !== STORAGE_KEY && event.key !== null) return
    enabled = stored()
    apply()
  }

  const onHide = () => {
    if (pending) interrupted = true
    letGo()
    if (enabled) become("waiting")
  }

  if (supported) {
    doc.addEventListener("visibilitychange", apply)
    win.addEventListener("pageshow", apply)
    win.addEventListener("pagehide", onHide)
    win.addEventListener("storage", onStorage)
    apply()
  } else {
    log("Wake lock: not supported here")
  }

  return {
    supported,
    enabled: () => enabled,
    state: () => state,
    set(on) {
      if (!supported || stopped) return
      enabled = !!on
      store(enabled)
      apply()
    },
    // Calls `callback` with each new state. Answers a function that stops it.
    subscribe(callback) {
      subscribers.add(callback)
      return () => subscribers.delete(callback)
    },
    stop() {
      if (!supported) return
      stopped = true
      doc.removeEventListener("visibilitychange", apply)
      win.removeEventListener("pageshow", apply)
      win.removeEventListener("pagehide", onHide)
      win.removeEventListener("storage", onStorage)
      letGo()
      subscribers.clear()
    }
  }
}

// The one for this page, made the first time it is asked for.
let shared = null
export function pageAwake() {
  shared ??= keepAwake()
  return shared
}

const SENTENCES = {
  unsupported: "This browser can't keep the screen on, so this device's own screen timeout applies.",
  off: "Off. This device's own screen timeout applies.",
  held: "On. The screen stays on while Joseph is in front.",
  waiting: "On. The screen stays on while Joseph is in front.",
  refused:
    "On, but the browser refused just now, as it may in battery saver or low power mode, " +
    "so the screen can still turn off. Joseph tries again when you come back to it.",
  released:
    "On, but the browser has stopped keeping the screen on, as it may in battery saver, " +
    "so the screen can turn off. Joseph tries again when you come back to it."
}

export const sentence = state => SENTENCES[state]

// The settings' checkbox (`data-keep-on`) and the line under it
// (`data-keep-on-state`). The server draws the section once and leaves it
// alone (phx-update="ignore"). `awake` is for tests.
export const KeepScreenOnSetting = {
  mounted() {
    const awake = this.awake ?? pageAwake()
    const box = this.el.querySelector("[data-keep-on]")
    const line = this.el.querySelector("[data-keep-on-state]")
    const show = () => {
      box.checked = awake.enabled()
      box.disabled = !awake.supported
      line.textContent = sentence(awake.state())
    }
    this.onChange = () => {
      awake.set(box.checked)
      show()
    }
    box.addEventListener("change", this.onChange)
    this.unsubscribe = awake.subscribe(show)
    show()
  },

  destroyed() {
    this.el.querySelector("[data-keep-on]")?.removeEventListener("change", this.onChange)
    this.unsubscribe?.()
  }
}
