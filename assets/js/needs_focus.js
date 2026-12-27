// Where the focus goes after a button of a row in the "Needs you" list
// was pressed and is gone: one that answered a question is disabled by
// then, or went with the row's body, and Now goes when its row leaves
// Later. The keyboard would be left on nothing. The row takes the focus:
// its answer line, which says what the answer was, or its own button
// once it is back in the list. Tab goes on from there to the next row.
//
// `row` is the row's id and `part` the part of it that takes the focus
// (`answer` or `toggle`), as the server pushed them, `active` the element
// that has the focus now, `body` the page's body and `byId` finds an
// element. A reader who has moved on to something else keeps their place.
export function needsFocusTarget(row, part, active, body, byId) {
  const container = byId(row)
  const target = byId(`${row}-${part}`)
  if (!container || !target) return null

  const lost = !active || active === body || !active.isConnected || active.disabled
  const inRow = active && active !== body && container.contains(active)

  if (!active || active === body || !active.isConnected || (inRow && lost)) return target
  return null
}
