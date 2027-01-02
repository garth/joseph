// The reader's place in a conversation, for a page that connects again.
//
// A page that lost its connection joins again, and the server then draws
// it afresh with no memory of what it had. So that a reader who went back
// stays where they are, the list of messages carries its place in
// data-place (JosephWeb.Place on the server writes it: the page, the
// conversation and the number of the first message on the page), and the
// LiveSocket sends it back with every join, as a connect parameter:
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
