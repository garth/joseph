// The reader's place in a conversation, for a page that connects again.
//
// A page that lost its connection joins again, and the server then draws
// it afresh with no memory of what it had. So that a reader who went back
// stays where they are, the list of messages carries its place in
// data-place (JosephWeb.Place on the server writes it: the page, the
// conversation, the number of the first message on the page, and "end"
// for a History page that holds its conversation's last message), and
// the LiveSocket sends it back with every join, as a connect parameter:
//
//     new LiveSocket("/live", Socket, {params: view => ({place: place(view)})})
//
// LiveView calls `params` with the element of the view that joins. A view
// that is being gone to is still empty then, so only a view that joins
// again has a place to send. The server checks what it is sent.
//
// A page that holds the end comes back with the last messages from its
// place on, which is what a reader at the end is there for, and those can
// be fewer than it had. So the place says "end" only when the reader is
// at the end of `page` as the join is sent: for a reader who went back,
// the server counts from the first message, and theirs is still there.
export const place = (view, page = scroller()) => {
  const list = view && typeof view.querySelector === "function" ? view.querySelector("[data-place]") : null
  const kept = list ? list.getAttribute("data-place") : null
  return kept && kept.endsWith(END) && page && !atPageEnd(page) ? kept.slice(0, -END.length) : kept
}

const END = ":end"
const scroller = () => (typeof document === "undefined" ? null : document.scrollingElement)

// Whether the list's page holds its conversation's last message.
export const holdsEnd = list => (list.getAttribute("data-place") || "").endsWith(END)

// Whether the page is scrolled to its end, or as good as.
export const atPageEnd = (page = scroller()) => page.scrollHeight - page.scrollTop - page.clientHeight < 40

// Whether the change a hook is being told of is its view drawn again at a
// join. The hook calls this when it is mounted and at every change.
//
// LiveView's `disconnected` and `reconnected` do not say it. When the
// connection goes a second time before the first join's answer is drawn,
// as it can while a transition holds the answer back, LiveView draws both
// answers and calls `reconnected` after the first. So this goes by the
// number of joins LiveView counts for the view (`joinCount` in its
// view.ts), which it raises before it draws each one. The name is
// LiveView's own and not part of its interface:
// assets/test/place_dom.test.mjs runs LiveView's client itself and fails
// when the count is no longer there.
export const joined = hook => {
  const count = typeof hook.__view === "function" ? hook.__view().joinCount : 0
  const again = hook.joinsSeen !== undefined && count !== hook.joinsSeen
  hook.joinsSeen = count
  return again
}

// The join draws the list again, and a message that changed height while
// the page was away, as one that got a reaction has, moves every message
// after it. LiveView takes a list's messages out before it tells the
// list's hook of a change, so the hook notes the message in sight
// beforehand, at each scroll (`inSight`), and after a join puts it back
// where it stood by scrolling by as much as it has moved (`shifted`).
//
// The first message of `list` that reaches below `top`, which is where
// what the reader sees begins, and where it stands, with how far the list
// or the page is scrolled just then (`scrolled`).
export const inSight = (list, top = 0, scrolled = 0) => {
  for (const el of list.children) {
    if (el.id && el.getBoundingClientRect().bottom > top) return {el, top: el.getBoundingClientRect().top, scrolled}
  }
  return null
}

// How far a noted message has moved on the screen since. Nothing for one
// that has left the page, or has hardly moved.
export const moved = noted => {
  const by = noted && noted.el.isConnected ? noted.el.getBoundingClientRect().top - noted.top : 0
  return Math.abs(by) >= 1 ? by : 0
}

// How far a message noted by `inSight` has moved within what scrolls,
// which is scrolled by `scrolled` now. A scroll that went on since the
// message was noted, as one that is on its way to a message does between
// one scroll event and the next, is not a move: only what changed height
// above the message is.
export const shifted = (noted, scrolled) => {
  const by = noted && noted.el.isConnected ? noted.el.getBoundingClientRect().top + scrolled - noted.top - noted.scrolled : 0
  return Math.abs(by) >= 1 ? by : 0
}
