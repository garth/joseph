// Keeps the screen on while Joseph is in front, with the Screen Wake Lock
// API, for as long as there is a reason to:
//
//   * the setting: the user has switched it on for this device. It is off
//     until somebody does;
//   * dictation: one is listening or waiting for its text
//     (assets/js/dictation.js);
//   * reading aloud: a reply is being read (assets/js/read_aloud.js);
//   * a quick answer: the server is asked for one over the lock screen, or
//     the Android app is reading it (assets/js/assist.js).
//
// The lock is held while any of them stands, so the end of one never drops
// another's. With none, the device's own screen timeout applies. A reason
// other than the setting is taken with `hold`, which answers the function
// that gives it back; `screenReason` makes a switch of that.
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
// what happened, where the setting is on and nowhere else, and it is asked
// for again when the page is next shown, when the setting is switched off
// and on, or when another reason is taken.

export const STORAGE_KEY = "joseph:keep-screen-on"

// The reasons besides the setting.
export const DICTATION = "dictation"
export const READ_ALOUD = "read-aloud"
export const QUICK_ANSWER = "quick-answer"

// Where the setting stands, for the settings: "unsupported", "off" (not
// chosen, whatever other reason holds the lock), "held", "waiting" (chosen,
// and the page is hidden or the answer is not in yet), "refused" (the
// request was turned down) or "released" (the browser took the lock back
// from a page on screen).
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
  // Where the lock stands, whatever the reason it is wanted for.
  let phase = "waiting"
  // The reasons taken with `hold`, each an object of its own, so that two
  // of one name are given back one at a time.
  const reasons = new Set()
  let sentinel = null
  let pending = false
  // Whether the page was hidden while the request now out was waiting.
  let interrupted = false
  let stopped = false
  const subscribers = new Set()

  const visible = () => doc.visibilityState === "visible"
  const wanted = () => (enabled || reasons.size > 0) && !stopped && visible()

  const state = () => (!supported ? "unsupported" : enabled ? phase : "off")
  // What the subscribers were last told.
  let told = state()

  const publish = () => {
    const next = state()
    if (next === told) return
    told = next
    for (const callback of [...subscribers]) callback(next)
  }

  const become = next => {
    phase = next
    publish()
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
    become("waiting")
  }

  // The setting changed: the lock and the settings follow it.
  const choose = on => {
    enabled = on
    apply()
    publish()
  }

  const onStorage = event => {
    if (event.key !== STORAGE_KEY && event.key !== null) return
    choose(stored())
  }

  const onHide = () => {
    if (pending) interrupted = true
    letGo()
    become("waiting")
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
    state,
    set(on) {
      if (!supported || stopped) return
      store(!!on)
      choose(!!on)
    },
    // Takes a reason to keep the screen on. Answers the function that gives
    // it back, which does nothing the second time.
    hold(name) {
      const reason = {name}
      if (!supported || stopped) return () => {}
      reasons.add(reason)
      apply()
      return () => {
        if (!reasons.delete(reason)) return
        // A moment later, so that a reason that ends as the next begins
        // (one reply after another, reading cut short by a dictation)
        // does not let the lock go in between.
        queueMicrotask(() => {
          if (!stopped && !wanted()) apply()
        })
      }
    },
    // The names of the reasons taken with `hold`, for tests.
    reasons: () => [...reasons].map(reason => reason.name),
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
      reasons.clear()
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

// A switch for one reason: `true` takes it and `false` gives it back, and
// either may come twice. `awake` answers the page's controller, and is for
// tests.
export function screenReason(name, awake = pageAwake) {
  let release = null
  return on => {
    if (on) {
      release ??= awake().hold(name)
    } else {
      release?.()
      release = null
    }
  }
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
// (`data-keep-on-state`). `data-keep-on-note`, which says what else
// keeps the screen on, is hidden in a browser that cannot keep it on. The server draws the section once and leaves it alone
// (phx-update="ignore"). `awake` is for tests.
export const KeepScreenOnSetting = {
  mounted() {
    const awake = this.awake ?? pageAwake()
    const box = this.el.querySelector("[data-keep-on]")
    const line = this.el.querySelector("[data-keep-on-state]")
    const note = this.el.querySelector("[data-keep-on-note]")
    if (note) note.hidden = !awake.supported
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
