// Where the focus goes when the item of a list that had it has gone, or
// the button in it that was pressed has. Answering a question in the
// "Needs you" list takes its row away, and so do an answer on another
// device, a question that lapses and a pull request that is merged. The
// keyboard would be left on nothing.
//
// The item itself comes first, for one that only changed its place, then
// the items that came after it, nearest first, then those before it. Of
// each it is the first button, which unfolds a row or a group. A list with
// nothing left gives the focus to the first of its `data-keep-focus` ids
// that is shown.

// The ids to try, best first. `before` and `after` are the ids of the
// list's items, in order, before and after the change.
export function heirs(id, before, after) {
  const at = before.indexOf(id)
  const following = at < 0 ? [] : before.slice(at + 1)
  const preceding = at < 0 ? [] : before.slice(0, at).reverse()
  const left = new Set(after)
  return [id, ...following, ...preceding].filter(other => left.has(other))
}

// Hidden with `visibility`, an element keeps its box, so a box alone does
// not make one shown.
const shown = el =>
  el.getClientRects().length > 0 && getComputedStyle(el).visibility === "visible"

// The `heir` of a list for `ListMotion`, or null for a list that has no
// `data-keep-focus`.
export function keepFocus(list) {
  if (!("keepFocus" in list.dataset)) return null
  return (id, before, after) => {
    const byId = other => document.getElementById(other)
    const buttons = heirs(id, before, after).map(other => byId(other)?.querySelector("button"))
    const outside = list.dataset.keepFocus.split(" ").map(byId)
    return [...buttons, ...outside].find(el => el && shown(el)) ?? null
  }
}
