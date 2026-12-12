// Where the focus goes after a task's card was archived or unarchived from
// its own button: the button that took the pressed one's place, or the
// card's session link, or failing those the card that came after it (or
// before it), or the list's heading. The heading is hidden while the
// search box is open, so the box comes after it. Only an element that is
// shown can take the focus: a hidden one would leave it on the page's body.
//
// `detail` is what the server pushed (`card`, `button`), `noted` the
// neighbours noted at the click (`next`, `previous`), `byId` finds an
// element and `shown` says whether it is shown.
export function cardFocusTarget(detail, noted, byId, shown) {
  const ids = [
    detail.button && `${detail.card}-${detail.button}`,
    `${detail.card}-session`,
    noted.next && `${noted.next}-link`,
    noted.previous && `${noted.previous}-link`,
    "tasks-heading",
    "tasks-search-input",
  ]

  for (const id of ids) {
    const el = id && byId(id)
    if (el && shown(el)) return el
  }

  return null
}
