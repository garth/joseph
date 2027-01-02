// Keeps an old copy of the page from being written over a fresh one after
// the page has connected again.
//
// While an event waits for its reply, LiveView locks the element it came
// from: a change from the server goes into a copy of that element, which
// LiveView keeps on the element itself, and the copy is written over the
// element when the reply arrives. When the connection is lost first, the
// reply never comes. LiveView 1.2.18 then takes the lock off as the page
// joins again but leaves the copy where it was. The next event from the
// same element finds that copy, and its reply writes it over the page: the
// text and the lists go back to what they were before the page joined, and
// a list that only ever grows (a stream, such as the conversation) gets
// its old entries added after the newest ones. Nothing puts that right
// but loading the page again.
//
// A phone does this often. The app's page is frozen in the background, the
// server drops its connection, and on the way back the page reports that
// it is on screen and takes the changes that were waiting for it before it
// learns that the connection is gone.
//
// So the copies are thrown away when a view has joined. Every copy there
// is at that moment belongs to an event from before the join, because
// LiveView takes a change into a copy only after the join is done.
//
// The two names are LiveView's own (PHX_PRIVATE and PHX_REF_LOCK in its
// constants.ts). They are not part of its interface, so
// assets/test/stale_copies_dom.test.mjs runs LiveView's client itself and
// fails when this no longer does its work.
const PRIVATE = "phxPrivate"
const LOCK = "data-phx-ref-lock"
const TELEPORTED = "data-phx-teleported"

// Whether a message from the socket is the server's answer that a LiveView
// has joined. A join's reply carries the join's own reference.
export const joined = msg =>
  Boolean(msg) &&
  msg.event === "phx_reply" &&
  msg.ref !== null &&
  msg.ref !== undefined &&
  msg.ref === msg.join_ref &&
  typeof msg.topic === "string" &&
  msg.topic.startsWith("lv:") &&
  msg.payload?.status === "ok"

// Throws away the copies kept on the elements of the view with this id,
// and on what it has moved elsewhere in the page (a portal). Gives the
// number thrown away.
export function dropCopies(id, doc = document) {
  const view = doc.getElementById(id)
  const roots = Array.from(doc.querySelectorAll(`[${TELEPORTED}]`)).filter(
    el => el.getAttribute(TELEPORTED) === id,
  )
  if (view) roots.push(view)

  let dropped = 0
  const drop = el => {
    if (!el[PRIVATE] || !(LOCK in el[PRIVATE])) return
    delete el[PRIVATE][LOCK]
    dropped += 1
  }
  for (const root of roots) {
    drop(root)
    root.querySelectorAll("*").forEach(drop)
  }
  return dropped
}

// Throws the copies away each time a view of this LiveSocket has joined.
// The socket tells its channels about a message before it calls this, so
// LiveView has taken its locks off by then and has not yet drawn the page
// it was sent, or has drawn it without a pause in between.
export function dropStaleCopies(liveSocket, doc = document) {
  liveSocket.socket.onMessage(msg => {
    if (joined(msg)) dropCopies(msg.topic.slice("lv:".length), doc)
  })
}
