// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {cardFocusTarget} from "../js/card_focus.js"

// A page of elements by id, each shown unless it is in `hidden`.
function page(ids, hidden = []) {
  const els = Object.fromEntries(ids.map(id => [id, {id, hidden: hidden.includes(id)}]))
  return [id => els[id] ?? null, el => !el.hidden]
}

test("goes to the button that took the pressed one's place", () => {
  const [byId, shown] = page(["task-a-unarchive", "task-a-session", "tasks-heading"])
  const target = cardFocusTarget({card: "task-a", button: "unarchive"}, {}, byId, shown)
  assert.equal(target.id, "task-a-unarchive")
})

test("goes to the next card when the card left the list", () => {
  const [byId, shown] = page(["task-b-link", "task-c-link", "tasks-heading"])
  const target = cardFocusTarget({card: "task-a"}, {next: "task-b", previous: "task-c"}, byId, shown)
  assert.equal(target.id, "task-b-link")
})

test("goes to the heading when the list is empty", () => {
  const [byId, shown] = page(["tasks-heading", "tasks-search-input"], ["tasks-search-input"])
  assert.equal(cardFocusTarget({card: "task-a"}, {}, byId, shown).id, "tasks-heading")
})

test("goes to the search box when the last result of a search left the list", () => {
  // The heading is hidden while the search is open.
  const [byId, shown] = page(["tasks-heading", "tasks-search-input"], ["tasks-heading"])
  assert.equal(cardFocusTarget({card: "task-a"}, {}, byId, shown).id, "tasks-search-input")
})

test("passes over anything hidden", () => {
  const [byId, shown] = page(["task-a-session", "task-b-link"], ["task-a-session"])
  const target = cardFocusTarget({card: "task-a"}, {next: "task-b"}, byId, shown)
  assert.equal(target.id, "task-b-link")
})
