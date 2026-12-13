// The pure parts of the widgets overlay's Arrange mode
// (JosephWeb.WidgetsComponent), kept apart from the DOM so that
// assets/test/widget_arrange.test.mjs can run them.

// Where a dragged card lands: its place among the other shown cards,
// counted from 0, when it is dropped on `target`, before it or after it.
// `order` is the ids of the shown cards as they stand. Dropping a card on
// itself, or on an id that is not shown, leaves it where it is.
export function dropIndex(order, dragged, target, after) {
  const from = order.indexOf(dragged)
  if (from < 0) return null
  if (target === dragged || !order.includes(target)) return from
  const others = order.filter(id => id !== dragged)
  const at = others.indexOf(target)
  return after ? at + 1 : at
}

// Whether a drop at `index` would change anything.
export function moves(order, dragged, index) {
  return index !== null && index !== order.indexOf(dragged)
}

// The text of the message box after "Ask Joseph about this": the line that
// names the widget goes in an empty box, and after what is there,
// on a line of its own, in a box that holds a draft.
export function withAsk(existing, line) {
  const kept = (existing || "").replace(/\s+$/, "")
  return kept === "" ? line : `${kept}\n\n${line}`
}
