// The reply box in a row of the "Needs you" list (assets/js/row_reply.js)
// in a real browser: what sends, what is kept when the row is folded or the
// page is loaded again, and where the words go when the row leaves.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// and is skipped without either.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const js = join(root, "assets", "js")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")

function chromiumPath() {
  if (process.env.CHROMIUM_PATH) return process.env.CHROMIUM_PATH
  const cache = join(homedir(), ".cache", "ms-playwright")
  if (!existsSync(cache)) return null
  return (
    readdirSync(cache)
      .filter(name => /^chromium-\d+$/.test(name))
      .sort((a, b) => Number(b.split("-")[1]) - Number(a.split("-")[1]))
      .map(name => join(cache, name, "chrome-linux64", "chrome"))
      .find(existsSync) || null
  )
}

const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"

// `unfold` draws a row's form as the server does and mounts its hook, and
// `fold` takes it away. LiveView's own listener stands on the window.
const PAGE = `<!doctype html>
<html><body>
<div id="copy-toast" role="status"></div>
<textarea id="message-body"></textarea>
<div id="rows"></div>
<script type="module">
  import {RowDrafts, RowReply, installRowReplies} from "/js/row_reply.js"
  installRowReplies()
  window.sent = []
  window.addEventListener("submit", event => {
    event.preventDefault()
    const data = new FormData(event.target)
    window.sent.push({
      form: event.target.id, body: data.get("body"), key: data.get("key"), decision: data.get("decision"),
    })
  })
  // The server's answer to which of the kept words it has. "connected"
  // mounts the element that asks, as LiveView does when it has joined.
  window.taken = []
  window.asked = []
  window.connected = () =>
    Object.assign(Object.create(RowDrafts), {
      async pushEvent(event, {keys}) {
        window.asked.push({event, keys})
        return {taken: keys.filter(key => window.taken.includes(key))}
      },
    }).mounted()
  window.unfold = (id, decision = id + "@1;1", about = "the row " + id) => {
    const form = document.createElement("form")
    form.id = id
    form.dataset.decision = decision
    form.dataset.about = about
    form.innerHTML = '<input type="hidden" name="key" data-message-key>' +
      '<input type="hidden" name="decision" data-message-decision>' +
      '<textarea name="body" rows="1" id="' + id + '-body"></textarea><button id="' + id + '-send">Send</button>'
    document.getElementById("rows").append(form)
    Object.assign(Object.create(RowReply), {el: form}).mounted()
  }
  window.fold = id => document.getElementById(id).remove()
  window.push = (event, detail) => window.dispatchEvent(new CustomEvent("phx:" + event, {detail}))
  window.ready = true
</script>
</body></html>`

let shared = null
test.after(() => shared?.close())

async function open(t, options = {}) {
  if (!shared) {
    const {chromium} = await import(pathToFileURL(driver).href)
    shared = await chromium.launch({executablePath: chrome})
  }
  const context = await shared.newContext(options)
  t.after(() => context.close())
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = join(js, pathname.replace("/js/", ""))
    if (pathname.startsWith("/js/") && existsSync(file))
      return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  const load = async () => {
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
  }
  await load()
  return {
    page,
    load,
    connected: taken => page.evaluate(taken => {
      window.taken = taken || []
      window.connected()
    }, taken),
    unfold: (id, decision) => page.evaluate(([id, decision]) => window.unfold(id, decision ?? undefined), [id, decision]),
    fold: id => page.evaluate(id => window.fold(id), id),
    push: (event, detail) => page.evaluate(([event, detail]) => window.push(event, detail), [event, detail]),
    sent: () => page.evaluate(() => window.sent),
    value: id => page.inputValue(`#${id}`),
    toast: () => page.textContent("#copy-toast"),
  }
}

test("Enter sends, Shift+Enter makes a line, and white space is not sent", {skip}, async t => {
  const {page, unfold, sent, value} = await open(t)
  await unfold("a")
  await page.focus("#a-body")
  await page.keyboard.type("  ")
  await page.keyboard.press("Enter")
  assert.deepEqual(await sent(), [])

  await page.fill("#a-body", "")
  await page.keyboard.type("one")
  await page.keyboard.press("Shift+Enter")
  await page.keyboard.type("two")
  await page.keyboard.press("Enter")
  const [first] = await sent()
  assert.equal(first.body.replaceAll("\r\n", "\n"), "one\ntwo")
  assert.match(first.key, /^[0-9a-f]{32}$/)
  assert.equal(await value("a-body"), "one\ntwo", "the words stay until the server has them")
})

test("the same words keep their key, and other words get another", {skip}, async t => {
  const {page, unfold, sent} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "yes")
  await page.click("#a-send")
  await page.click("#a-send")
  await page.fill("#a-body", "no")
  await page.click("#a-send")
  const keys = (await sent()).map(({key}) => key)
  assert.equal(keys[0], keys[1])
  assert.notEqual(keys[1], keys[2])
})

test("on a touch screen Enter makes a line and the button sends", {skip}, async t => {
  const {page, unfold, sent, value} = await open(t, {hasTouch: true, isMobile: true})
  await unfold("a")
  await page.focus("#a-body")
  await page.keyboard.type("yes")
  await page.keyboard.press("Enter")
  assert.deepEqual(await sent(), [])
  assert.equal(await value("a-body"), "yes\n")
  await page.tap("#a-send")
  assert.equal((await sent()).length, 1)
})

test("what is typed outlives a fold and a new load, until the server has it", {skip}, async t => {
  const {page, load, unfold, fold, push, sent, value} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "half a thought")
  await fold("a")
  await push("needs:forms", {forms: ["a"]})
  await unfold("a")
  assert.equal(await value("a-body"), "half a thought")

  await load()
  await push("needs:forms", {forms: ["a", "b"]})
  await unfold("a")
  assert.equal(await value("a-body"), "half a thought")

  await page.click("#a-send")
  const [{key}] = await sent()
  await push("needs:sent", {form: "a", key})
  assert.equal(await value("a-body"), "")
  await fold("a")
  await unfold("a")
  assert.equal(await value("a-body"), "")
})

test("words in a row that has gone move to the message box, after what is there", {skip}, async t => {
  const {page, load, connected, unfold, fold, push, value, toast} = await open(t)
  await connected()
  await unfold("a")
  await page.fill("#a-body", "half a thought")
  await page.fill("#message-body", "Good morning.")
  await fold("a")
  await push("needs:forms", {forms: ["b"]})
  assert.equal(await value("message-body"), "Good morning.\n\nAbout the row a:\nhalf a thought")
  assert.match(await toast(), /in the message box/)
  await push("needs:forms", {forms: []})
  assert.equal(await value("message-body"), "Good morning.\n\nAbout the row a:\nhalf a thought", "once only")

  // The row went while the page was away.
  await unfold("b")
  await page.fill("#b-body", "and another")
  await load()
  await push("needs:forms", {forms: []})
  assert.equal(await value("message-body"), "", "the server has not said yet which words it has")
  await connected()
  await page.waitForFunction(() => document.getElementById("message-body").value !== "")
  assert.equal(await value("message-body"), "About the row b:\nand another")
})

// The connection dropped between the reply and the word that it was taken,
// and the row went with it.
test("words the server has already are not offered again", {skip}, async t => {
  const {page, load, connected, unfold, push, sent, value} = await open(t)
  await connected()
  await unfold("a")
  await page.fill("#a-body", "yes, that one")
  await page.click("#a-send")
  const [{key}] = await sent()
  await unfold("b")
  await page.fill("#b-body", "not sent yet")

  await load()
  await push("needs:forms", {forms: []})
  await connected([key])
  await page.waitForFunction(() => document.getElementById("message-body").value !== "")
  assert.equal(await value("message-body"), "About the row b:\nnot sent yet")
  const [asked] = await page.evaluate(() => window.asked)
  assert.equal(asked.event, "need_drafts")
  assert.equal(asked.keys.length, 2)

  // A box that is still there is emptied of them too.
  await unfold("c")
  await page.fill("#c-body", "no")
  await page.click("#c-send")
  const [again] = await sent()
  await page.evaluate(key => window.taken.push(key), again.key)
  await push("needs:forms", {forms: ["c"]})
  await page.waitForFunction(() => document.getElementById("c-body").value === "")
})

test("the word that a reply was taken leaves what was typed since", {skip}, async t => {
  const {page, unfold, fold, push, sent, value} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "yes")
  await page.click("#a-send")
  const [{key}] = await sent()
  await page.fill("#a-body", "yes, but not today")
  await push("needs:sent", {form: "a", key})
  assert.equal(await value("a-body"), "yes, but not today")
  await fold("a")
  await unfold("a")
  assert.equal(await value("a-body"), "yes, but not today")
})

test("words are sent on what was asked when they were begun, until the server refuses", {skip}, async t => {
  const {page, unfold, fold, push, sent, value} = await open(t)
  await unfold("a", "a@1;1")
  await page.fill("#a-body", "yes")

  // The row asks something else now.
  await fold("a")
  await unfold("a", "a@2;1")
  await page.fill("#a-body", "yes, both")
  await page.click("#a-send")
  const [first] = await sent()
  assert.equal(first.decision, "a@1;1")

  // A refusal of other words changes nothing.
  await push("needs:refused", {form: "a", key: "0".repeat(32), decision: "a@3;1", about: "the third"})
  await page.click("#a-send")
  assert.equal((await sent())[1].decision, "a@1;1")

  await push("needs:refused", {form: "a", key: first.key, decision: "a@2;1", about: "the second"})
  assert.equal(await value("a-body"), "yes, both")
  await page.click("#a-send")
  assert.equal((await sent())[2].decision, "a@2;1")

  // An empty box begins afresh with what the row says.
  await page.fill("#a-body", "")
  await page.evaluate(() => { document.getElementById("a").dataset.decision = "a@4;1" })
  await page.fill("#a-body", "no")
  await page.click("#a-send")
  assert.equal((await sent())[3].decision, "a@4;1")
})

test("a line that says why nothing was sent is scrolled into view", {skip}, async t => {
  const {page, push} = await open(t)
  await page.evaluate(() => {
    document.body.insertAdjacentHTML("beforeend", `<div style="height: 3000px"></div><p id="need-a-line-note">Not sent</p>`)
  })
  const seen = () =>
    page.evaluate(() => document.getElementById("need-a-line-note").getBoundingClientRect().top < window.innerHeight)
  assert.equal(await seen(), false)
  await push("needs:noted", {row: "need-gone"})
  assert.equal(await seen(), false)
  await push("needs:noted", {row: "need-a"})
  assert.equal(await seen(), true)
})
