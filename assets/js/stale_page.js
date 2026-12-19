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
