// Where the focus goes after a question was answered from the "Needs you"
// list with one of its buttons. The button is disabled by then, or gone
// with the row's body, so the keyboard would be left on nothing. The
// answered row takes the focus: it says what the answer was, and Tab
// goes on from it to the next row.
//
// `row` is the row's id, as the server pushed it, `active` the element
// that has the focus now, `body` the page's body and `byId` finds an
// element. A reader who has moved on to something else keeps their place.
export function needsFocusTarget(row, active, body, byId) {
  const container = byId(row)
  const answer = byId(`${row}-answer`)
  if (!container || !answer) return null

  const lost = !active || active === body || !active.isConnected || active.disabled
  const inRow = active && active !== body && container.contains(active)

  if (!active || active === body || (inRow && lost)) return answer
  return null
}
