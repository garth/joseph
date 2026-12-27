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

test("a bare domain with a path or a query is left out, in text or in inline code", () => {
  assert.deepEqual(sentences(el("p", "Reset it at example.com/reset?token=abc123 today")), ["Reset it at today."])
  assert.deepEqual(sentences(el("p", "Open ", el("code", "joseph.example.com/files/x"), " now")), ["Open now."])
  assert.deepEqual(sentences(el("p", "It runs on localhost:4000/dev and api.example.org:8443/v1?key=1")), ["It runs on and."])
  assert.deepEqual(sentences(el("p", "Ask 10.0.0.7:8080/status")), ["Ask."])
  assert.deepEqual(sentences(el("p", el("a", "example.com/a/b"), " is gone")), ["is gone."])
  // A domain alone, a file name, a line in a file and a version are words.
  assert.deepEqual(sentences(el("p", "See example.com, read_aloud.js, assist.js:93 and 0.4.0")), [
    "See example.com, read_aloud.js, assist.js:93 and 0.4.0.",
  ])
})

// Made up here, and put together so that no scanner takes them for real.
const TOKENS = {
  "a GitHub token": "gh" + "p_" + "a1B2".repeat(9),
  "a GitHub fine-grained token": "github" + "_pat_" + "11ABCDEFG0" + "abcdEFGH".repeat(5),
  "a GitLab token": "gl" + "pat-" + "AbCdEfGhIjKlMnOpQrSt",
  "a Stripe key": "sk" + "_live_" + "abcdefghijklmnopqrstuvwX",
  "an Anthropic key": "sk" + "-ant-" + "api03-" + "aB-cD_eF".repeat(8),
  "an OpenAI key": "sk" + "-proj-" + "AbCdEfGh".repeat(5),
  "an AWS key id": "AK" + "IA" + "ABCDEFGHIJKLMNOP",
  "a Google key": "AI" + "za" + "SyAbCdEf-GhIjKlMnOpQrStUvWxYz_aBcDe",
  "a Slack token": "xo" + "xb-" + "123456789012-abcdefGHIJKL",
  "an npm token": "np" + "m_" + "AbCdEfGhIj".repeat(3),
  "a JSON Web Token": "ey" + "JhbGciOiJIUzI1NiJ9" + ".ey" + "JzdWIiOiJhYmMifQ" + ".abc-DEF_ghiJKL",
  "an encrypted one": "ey" + "JhbGciOiJkaXIifQ" + "..abcdefgh.ijklmnop.qrstuvwx",
  "a run of hexadecimal": "3f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c",
  "a long hash": "3f9a8b7c6d5e4f3a".repeat(4),
  "Base64": "wJ4lrXUt/nFEMI/K7MDENG+bPx3RfiCYzEXAMP",
  "Base64 for addresses": "hT9k_xQ2m-Lw8Vz_b4Nc-Rj7Yd_e1Fs-Gp",
}

test("a key or a token is never read out, and the voice says that one is there", () => {
  for (const [what, token] of Object.entries(TOKENS)) {
    assert.equal(tidy(`Use ${token} for it`), "Use a key, not read out for it.", what)
    assert.equal(tidy(`TOKEN=${token}.`), "TOKEN=a key, not read out.", what)
    assert.deepEqual(sentences(el("p", "The key is ", el("code", token), ".")), ["The key is a key, not read out."], what)
  }
  const pem = ["-----BEGIN OPENSSH PRIVATE " + "KEY-----", "b3BlbnNz", "aC1rZXkt", "-----END OPENSSH PRIVATE " + "KEY-----"]
  assert.equal(tidy(`It is ${pem.join("\n")} here`), "It is a key, not read out here.")
  // One that is cut short is still a key.
  assert.equal(tidy(`It is ${pem.slice(0, 2).join(" ")}`), "It is a key, not read out.")
  // A password in an address goes with the address.
  assert.equal(tidy("It uses postgres://joseph:hunter2@db.example.com/joseph now"), "It uses now.")
})

test("what a key's name is given is never read out, however short", () => {
  for (const [written, said] of [
    ["API_KEY=fqbmxiteX9fqbmxi", "API_KEY=a key, not read out."],
    ["Set DB_PASSWORD=hunter, then restart.", "Set DB_PASSWORD=a key, not read out, then restart."],
    ["client_secret: abcdefgh.", "client_secret: a key, not read out."],
    ['It has "apiKey": "correct horse" in it', 'It has "apiKey": "a key, not read out" in it.'],
    ["TOKEN = abcdefgh", "TOKEN = a key, not read out."],
    ["password=swordfish", "password=a key, not read out."],
    ["The password: hunter2!", "The password: a key, not read out!"],
    // The whole of a hash that is a key is not a commit's.
    ["SECRET=6a13ef8c2d4b5a6978f0e1d2c3b4a5968778695a", "SECRET=a key, not read out."],
  ])
    assert.equal(tidy(written), said)
})

test("a mixed run of twelve letters and digits is a key", () => {
  assert.equal(tidy("Use a1B2c3D4e5F6 for it"), "Use a key, not read out for it.")
  assert.equal(tidy("Use kT7pQ2xV9mL4rZ8 for it"), "Use a key, not read out for it.")
})

test("a word for a key in a sentence silences nothing after it", () => {
  for (const words of [
    "The key: press Enter.",
    "The secret: patience.",
    "Password: at least 12 characters.",
    "Next token: 2026-12-26.",
    "The key: 14-Dec-2026.",
    "The token: v0.6.0-rc1 and up.",
    "The key: assist2.js:93.",
    "A key:value pair, and primary_key: true.",
    "It used 1200 tokens: 800 in and 400 out.",
    "The key is under the mat = the usual place.",
  ])
    assert.equal(tidy(words), words)
})

test("a commit's whole hash is left out", () => {
  assert.deepEqual(sentences(el("p", "Commit 6a13ef8c2d4b5a6978f0e1d2c3b4a5968778695a is on master")), ["Commit is on master."])
})

test("numbers, names, dates and file names are read", () => {
  for (const words of [
    "Your code is 482913.",
    "Call 07700 900123 or +447700900123.",
    "Card 4929123412341234 has 16 digits.",
    "The build took 1234567890123456789 nanoseconds.",
    "It is 1,204,331.50 pounds, up 12.5% on 2026-12-26.",
    "Commit 6a13ef8 is on master.",
    "On 52-Joseph-as-default-assistant-with-read-aloud.",
    "See lib/joseph/history/masks.ex and test/joseph_web/live/read_aloud_test.exs.",
    "Set npm_config_registry_address and sk-learn-something-else.",
    "The file is Screenshot_2026-12-26-at-14-05-Pixel-8-Pro.png.",
    "Counterrevolutionaries and internationalisation.",
    "Version 0.6.0, GPT-4 and Pixel-8-Pro.",
    "Version 2026.12.26-build20261226 is out.",
    "It ran at 20261226T1405Z and took 1234567890ns.",
    "See report20261226.pdf and IMG_20261226_140500.jpg.",
    "The ISO8601format and base64encoded columns.",
    "Internationalisation, 20270119090000_app_keys_unlock.exs and joseph-0.6.0-x86_64-linux.tar.gz.",
  ])
    assert.equal(tidy(words), words)
})
