// The mark JosephWeb.StalePage puts in the address of a page it reloads
// after an update (`_reloaded`, the server's version). It is taken out of
// the address before the LiveSocket reads it, and handed back to the
// server as the connect param `reloaded`, so that a page still served old
// files after its reload is not reloaded again and again.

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
// already reloaded for that version is not reloaded again.
export function onReload(reloaded, location = window.location) {
  let done = false
  return event => {
    const version = event.detail?.version
    if (done || typeof version !== "string" || version === reloaded) return
    done = true
    location.replace(reloadAddress(location.href, version))
  }
}
