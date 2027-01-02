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
export const place = view => {
  const list = view && typeof view.querySelector === "function" ? view.querySelector("[data-place]") : null
  return list ? list.getAttribute("data-place") : null
}

// The join draws the list again, and a message that changed height while
// the page was away, as one that got a reaction has, moves every message
// after it. LiveView takes a list's messages out before it tells the
// list's hook of a change, so the hook notes the message in sight
// beforehand, while the page is away (`inSight`), and after the join puts
// it back where it stood by scrolling by as much as it has moved (`moved`).
//
// The first message of `list` that reaches below `top`, which is where
// what the reader sees begins, and where it stands.
export const inSight = (list, top = 0) => {
  for (const el of list.children) {
    if (el.id && el.getBoundingClientRect().bottom > top) return {el, top: el.getBoundingClientRect().top}
  }
  return null
}

// How far a message noted by `inSight` has moved since. Nothing for one
// that has left the page, or has hardly moved.
export const moved = noted => {
  const by = noted && noted.el.isConnected ? noted.el.getBoundingClientRect().top - noted.top : 0
  return Math.abs(by) >= 1 ? by : 0
}
