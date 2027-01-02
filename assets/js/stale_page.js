// The mark JosephWeb.StalePage puts in the address of a page it reloads
// after an update (`_reloaded`, the server's version). It is taken out of
// the address before the LiveSocket reads it, and handed back to the
// server as the connect param `reloaded`, so that a page still served old
// files after its reload is not reloaded again and again.
//
// LiveView reloads the page by itself as well, when it cannot put a
// connection right (holdOwnReload). Both reloads wait for a page that is
// busy, which app.js says is one with a dictation or the assistant
// gesture's words in hand.

// How often a page that is busy is looked at again, in milliseconds.
const LOOK_MS = 1000
// The longest a busy page holds its reload back. A dictation ends inside
// it, in about thirteen minutes at the worst with the server's usual two
// minutes for a recording: the recording, the five minutes it may wait
// for a connection, the time its text may take before and again after
// that wait, and its corrections.
export const BUSY_MAX_MS = 20 * 60_000

// Answers the mark (or null) and the address without it (or null when
// there was none to take out), keeping the rest of the query and the
// fragment.
export function takeReloaded(href) {
  const url = new URL(href)
  const reloaded = url.searchParams.get("_reloaded")
  if (reloaded === null) return {reloaded: null, address: null}
  url.searchParams.delete("_reloaded")
  return {reloaded, address: url.pathname + url.search + url.hash}
}

// The address that loads the page at `href` again for the files of
// `version`: the same, fragment included, with the mark set to `version`.
export function reloadAddress(href, version) {
  const url = new URL(href)
  url.searchParams.set("_reloaded", version)
  return url.pathname + url.search + url.hash
}

// The server's `joseph:reload` event: the page's files are older than the
// server's. The page is replaced with its own address as it is now, so the
// reload adds no entry to the history and keeps a fragment set since the
// page was loaded. `reloaded` is the mark this page was loaded with: a page
// already reloaded for that version is not reloaded again. While `busy`
// says yes the reload waits, and it goes ahead at the second look in a row
// that finds the page free, which leaves a message just sent time to go.
// It waits BUSY_MAX_MS at the most, by the clock, so a page that slept
// through its wait reloads when it wakes.
export function onReload(reloaded, busy = () => false, location = window.location) {
  let done = false
  const reload = version => location.replace(reloadAddress(location.href, version))
  const whenFree = (version, free, until) => {
    window.setTimeout(() => {
      if (Date.now() >= until) return reload(version)
      if (busy()) return whenFree(version, 0, until)
      if (free === 1) return reload(version)
      whenFree(version, free + 1, until)
    }, LOOK_MS)
  }
  return event => {
    const version = event.detail?.version
    if (done || typeof version !== "string" || version === reloaded) return
    done = true
    if (busy()) whenFree(version, 0, Date.now() + BUSY_MAX_MS)
    else reload(version)
  }
}

// LiveView's own reload. It reloads the page, five to ten seconds later,
// when an event it sent gets no answer in thirty seconds, when the server
// closes the connection in good order, and when the page's view cannot
// join. The first of these is what a connection that died without a word
// looks like, and a reload then would take a recording with it. So while
// `busy` says yes the page gets a new connection in the reload's place,
// which is what the reload was for, and everything on the page joins
// again over it. When the page is busy no longer, or BUSY_MAX_MS have
// passed, it is reloaded after all if its view is still not connected.
//
// reloadWithJitter is LiveView's own and not part of what it promises, so
// own_reload_dom.test.mjs runs this against LiveView's real client. With a
// LiveView that no longer calls it, that test fails.
export function holdOwnReload(liveSocket, busy, {lookMs = LOOK_MS, maxMs = BUSY_MAX_MS} = {}) {
  const reload = liveSocket.reloadWithJitter.bind(liveSocket)
  let held = false
  liveSocket.reloadWithJitter = (view, log) => {
    // The connection closing below is one more reason of LiveView's.
    if (held) return
    if (!busy()) return reload(view, log)
    held = true
    const until = Date.now() + maxMs
    const socket = liveSocket.getSocket()
    socket.disconnect(() => socket.connect())
    const timer = window.setInterval(() => {
      if (busy() && Date.now() < until) return
      window.clearInterval(timer)
      held = false
      if (!view.isDestroyed() && !view.isConnected()) reload(view, log)
    }, lookMs)
  }
}
