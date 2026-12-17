import {test} from "node:test"
import assert from "node:assert/strict"
import {sentences, chunks, tidy, speechOf} from "../js/speech_text.js"

// Just enough of the DOM for speech_text.js.
const el = (tagName, ...children) => ({
  nodeType: 1,
  tagName: tagName.toUpperCase(),
  childNodes: children.map(child => (typeof child === "string" ? {nodeType: 3, nodeValue: child} : child)),
})

test("paragraphs, headings and list items are sentences of their own", () => {
  const root = el("div", el("h2", "Done"), el("p", "The tests pass"), el("ul", el("li", "one"), el("li", el("p", "two"))))
  assert.deepEqual(sentences(root), ["Done.", "The tests pass.", "one.", "two."])
})

test("code blocks are left out and inline code is read", () => {
  const root = el("div", el("p", "Run ", el("code", "mix test"), " now:"), el("pre", el("code", "mix test\nmix precommit")), el("p", "Then wait."))
  assert.deepEqual(sentences(root), ["Run mix test now:", "Then wait."])
})

test("links are read by their words, never their addresses", () => {
  const root = el(
    "p",
    "See ",
    el("a", "the pull request"),
    " or ",
    el("a", "https://github.com/garth/joseph/pull/1"),
    " and https://example.com/x?y=1. Also www.example.org/page"
  )
  assert.deepEqual(sentences(root), ["See the pull request or and. Also."])
})

test("an inline code that is an address is left out", () => {
  assert.deepEqual(sentences(el("p", "Open ", el("code", "http://localhost:4000/"), " please")), ["Open please."])
})

test("table rows are sentences and cells are separated by commas", () => {
  const root = el(
    "table",
    el("thead", el("tr", el("th", "Name"), el("th", "Count"))),
    el("tbody", el("tr", el("td", "Tasks"), el("td", "3")), el("tr", el("td", ""), el("td", "")))
  )
  assert.deepEqual(sentences(root), ["Name, Count.", "Tasks, 3."])
})

test("pictures and task boxes are left out", () => {
  const root = el("ul", el("li", el("input"), "Write the docs"), el("li", el("img"), "and the tests"))
  assert.deepEqual(sentences(root), ["Write the docs.", "and the tests."])
})

test("tidy keeps a sentence's own ending and adds a full stop otherwise", () => {
  assert.equal(tidy("  Is it done? "), "Is it done?")
  assert.equal(tidy("It is"), "It is.")
  assert.equal(tidy("He said \"go.\""), "He said \"go.\"")
  assert.equal(tidy(" , "), "")
})

test("chunks join short sentences and split long ones at sentence ends", () => {
  assert.deepEqual(chunks(["One.", "Two.", "Three."], 10), ["One. Two.", "Three."])
  const long = "First sentence here. Second sentence here. Third one."
  assert.deepEqual(chunks([long], 25), ["First sentence here.", "Second sentence here.", "Third one."])
})

test("a sentence with no ends is split at commas, then spaces, then anywhere", () => {
  assert.deepEqual(chunks(["alpha beta, gamma delta"], 12), ["alpha beta,", "gamma delta"])
  assert.deepEqual(chunks(["alpha beta gamma"], 11), ["alpha beta", "gamma"])
  assert.deepEqual(chunks(["abcdefghij"], 4), ["abcd", "efgh", "ij"])
  for (const chunk of chunks(["word ".repeat(400)], 50)) assert.ok(chunk.length <= 50)
})

test("speechOf gives the chunks of a message", () => {
  assert.deepEqual(speechOf(el("div", el("p", "Hello"), el("pre", "x"), el("p", "Bye"))), ["Hello. Bye."])
  assert.deepEqual(speechOf(el("div", el("pre", "only code"))), [])
})
