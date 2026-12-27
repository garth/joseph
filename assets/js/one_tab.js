// Which of the browser's open tabs reads a reply aloud. Each tab that
// shows the conversation sees every new reply, and each would read it.
// So a tab claims a reply before it reads it, with a Web Lock named after
// the reply, which the browser gives to one tab alone. It is kept, so that
// a tab that comes to the reply later leaves it too.
//
// A tab that is reading already claims at once, since the next reply goes
// after the one it reads. Then come the tabs in sight, and last those out
// of sight.
//
// Web Locks need HTTPS, or localhost. Without them every tab reads, and in
// the Android app, which has one page, there is nothing to share.

import {inApp} from "./android.js"

export const IN_SIGHT_MS = 100
export const OUT_OF_SIGHT_MS = 1_000

// The most claims a page keeps. The other tabs have long since passed over
// a reply this many replies back.
export const KEPT = 100
const kept = []

export const sharesReading = () => typeof navigator !== "undefined" && Boolean(navigator.locks) && !inApp()

// How long this tab leaves a new reply to the others, in milliseconds.
export function patience(reading, hidden = document.visibilityState === "hidden") {
  if (reading) return 0
  return hidden ? OUT_OF_SIGHT_MS : IN_SIGHT_MS
}

// The lock's name for a reply. Its number alone will not do, because the
// numbers begin again with each conversation.
export function nameOf(seq, chunks) {
  let sum = 0
  for (const letter of chunks.join(" ")) sum = (sum * 31 + letter.codePointAt(0)) >>> 0
  return `joseph:reply-${seq}-${sum.toString(36)}`
}

// Resolves to whether this tab is the one to read the reply of that name.
export function claim(name, locks = navigator.locks) {
  return new Promise(resolve => {
    const taken = lock => {
      resolve(lock !== null)
      if (!lock) return
      return new Promise(release => {
        kept.push(release)
        if (kept.length > KEPT) kept.shift()()
      })
    }
    // Refused outright, as in a browser that blocks the site's storage.
    locks.request(name, {ifAvailable: true}, taken).catch(() => resolve(true))
  })
}
