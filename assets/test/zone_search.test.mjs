// Tests for assets/js/zone_search.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {searchKey, matchZones} from "../js/zone_search.js"

const zones = [
  "America/Argentina/Buenos_Aires",
  "America/New_York",
  "America/Toronto",
  "Europe/London",
  "Europe/Paris",
  "US/Eastern",
].map(name => ({name, key: searchKey(name)}))
const names = (query, limit) => matchZones(zones, query, limit).map(z => z.name)

test("a key is lower case, with underscores and spaces as one space", () => {
  assert.equal(searchKey("America/New_York"), "america/new york")
  assert.equal(searchKey("  New   York "), "new york")
  assert.equal(searchKey("new_york"), "new york")
})

test("matches anywhere in the name, in any case", () => {
  assert.deepEqual(names("york"), ["America/New_York"])
  assert.deepEqual(names("New York"), ["America/New_York"])
  assert.deepEqual(names("TORONTO"), ["America/Toronto"])
  assert.deepEqual(names("buenos aires"), ["America/Argentina/Buenos_Aires"])
  assert.deepEqual(names("ronto"), ["America/Toronto"])
})

test("puts a city that starts with the search first", () => {
  assert.deepEqual(names("e"), [
    "US/Eastern",
    "Europe/London",
    "Europe/Paris",
    "America/Argentina/Buenos_Aires",
    "America/New_York",
    "America/Toronto",
  ])
  assert.deepEqual(names("y"), ["America/New_York"])
  assert.deepEqual(names("lon"), ["Europe/London"])
  assert.deepEqual(names("america").slice(0, 1), ["America/Argentina/Buenos_Aires"])
})

test("an empty search gives every zone, and the limit holds", () => {
  assert.equal(names("").length, zones.length)
  assert.equal(names("", 2).length, 2)
  assert.equal(names("a", 1).length, 1)
  assert.deepEqual(names("mars"), [])
})
