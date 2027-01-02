// Keeps an old copy of the page from being written over a fresh one after
// the page has connected again.
//
// While an event waits for its reply, LiveView locks the element it came
// from: a change from the server goes into a copy of that element, which
// LiveView keeps on the element itself, and the copy is written over the
// element when the reply arrives. When the connection is lost first, the
// reply never comes. LiveView 1.2.18 then takes the lock off as the view
// joins again (dropPendingRefs in its view.ts) but leaves the copy where it
// was. The next event from the same element finds that copy, and its reply
// writes it over the page: the text and the lists go back to what they
// were before the view joined, and a list that only ever grows (a stream,
// such as the conversation) gets its old entries added after the newest
// ones. Nothing puts that right but loading the page again.
//
// A phone does this often. The app's page is frozen in the background, the
// server drops its connection, and on the way back the page reports that
// it is on screen and takes the changes that were waiting for it before it
// learns that the connection is gone.
//
// LiveView makes and reads a copy only on an element that is locked, and
// when a reply unlocks an element it removes the copy first. So a copy on
// an element with no lock is one that the join left behind, whichever view
// the element belongs to, and a copy on a locked element is in use. This
// watches the lock, an attribute, and throws the copy away when the lock
// has gone and the copy has not.
//
// The check has to come before LiveView draws the page it was sent, which
// it does straight after it has taken the locks off. A hook can lock its
// element again while the page is drawn, in reconnected(), and a copy that
// is still there then is taken for a new one. So the check runs before
// every change LiveView makes to the page (dom.onPatchStart, one of
// LiveSocket's options), and the first of those after a join is the
// join's own. The answer to the join on the socket is too early: LiveView
// holds back what the server sends while a transition runs, so a change
// from before the loss can still make a copy after that answer has come.
//
// The two names are LiveView's own (PHX_PRIVATE and PHX_REF_LOCK in its
// constants.ts). They are not part of its interface, so
// assets/test/stale_copies_dom.test.mjs runs LiveView's client itself and
// fails when this no longer does its work.
const PRIVATE = "phxPrivate"
const LOCK = "data-phx-ref-lock"

// Throws away the copy on each of these elements that is not locked.
// Gives the number thrown away.
export function dropUnlocked(elements) {
  let dropped = 0
  for (const el of new Set(elements)) {
    if (el.hasAttribute(LOCK) || !el[PRIVATE] || !(LOCK in el[PRIVATE])) continue
    delete el[PRIVATE][LOCK]
    dropped += 1
  }
  return dropped
}

// Starts watching the locks of the whole page, and gives the function
// that LiveSocket calls before each change to the page:
//
//     new LiveSocket("/live", Socket, {dom: {onPatchStart: staleCopyGuard()}})
//
// The observer hears of a lock that was put on or taken off only after the
// code that did it has finished, which is too late when that same code
// goes on to draw the page. takeRecords gives what it has not heard yet,
// so the function LiveSocket calls looks at once. The observer's own call
// is for a join that waits before it draws, as one that first sends a
// form's values again does.
export function staleCopyGuard(doc = document, Observer = MutationObserver) {
  const check = records => dropUnlocked(records.map(record => record.target))
  const observer = new Observer(check)
  observer.observe(doc, {attributes: true, attributeFilter: [LOCK], subtree: true})
  return () => check(observer.takeRecords())
}
