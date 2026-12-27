// Closing an overlay (the OverlayPanel hook in assets/js/overlay.js) in a
// real browser: it goes without waiting for the server, and a panel left
// on the page after the server closed it can still be closed. LiveView is
// stood in for by a portal's template, which holds what the server draws,
// and by the few calls the hook makes.
//
// It needs playwright-core in dev/screenshots/node_modules (run.sh there
// installs it, or `npm install --prefix dev/screenshots`) and a Chromium:
// CHROMIUM_PATH, or the newest in ~/.cache/ms-playwright. Without either
// it is skipped, saying why.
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

const PAGE = `<!doctype html>
<html lang="en"><body>
<button id="settings-toggle">Settings</button>
<template id="settings-portal"><div id="settings-teleported"></div></template>
<div id="settings-teleported"></div>
<script type="module">
  import {OverlayPanel} from "/js/overlay.js"
  import {viewers} from "/js/viewers.js"
  const LAYER = \`<div id="settings-layer"><section id="settings-panel" data-title="settings-title"
    data-anchor="settings-toggle" data-close-button="settings-close" data-portal="settings-portal">
    <h2 id="settings-title" tabindex="-1">Settings</h2><button id="settings-close">Close</button></section></div>\`
  const template = document.getElementById("settings-portal").content.firstElementChild
  const page = document.getElementById("settings-teleported")
  const byId = id => document.getElementById(id)
  let hook = null

  // What the server draws, and the page after LiveView has applied it.
  window.serverDraws = open => { template.innerHTML = open ? LAYER : "" }
  window.applied = open => {
    window.serverDraws(open)
    if (open === !!byId("settings-layer")) return
    page.innerHTML = open ? LAYER : ""
    if (!open) return hook.destroyed()
    hook = Object.assign(Object.create(OverlayPanel), {
      el: byId("settings-panel"),
      js: () => ({
        setAttribute: (el, name, value) => el.setAttribute(name, value),
        removeAttribute: (el, name) => el.removeAttribute(name),
      }),
    })
    hook.mounted()
    // As the button's JS command does: the event, then the push.
    byId("settings-close").addEventListener("click", e =>
      e.target.dispatchEvent(new CustomEvent("joseph:overlay-closing", {bubbles: true})))
  }
  // The push that follows, when there is a connection; answered() is the
  // server's answer having been applied.
  window.push = () => {
    const lockComplete = new Promise(resolve => (window.answered = resolve))
    byId("settings-panel").dispatchEvent(new CustomEvent("phx:push:close", {bubbles: true, detail: {lockComplete}}))
  }
  window.rejoined = () => hook.reconnected()
  window.away = () => byId("settings-panel").dispatchEvent(new CustomEvent("joseph:overlay-closing", {bubbles: true}))
  window.state = () => ({
    onPage: !!byId("settings-layer"),
    shown: byId("settings-panel")?.checkVisibility() ?? false,
    back: viewers.anyOpen(),
    focus: document.activeElement.id,
  })
  document.getElementById("settings-toggle").focus()
  window.applied(true)
  window.ready = true
</script></body></html>`

const SHOWN = {onPage: true, shown: true, back: true, focus: "settings-title"}
const HIDDEN = {onPage: true, shown: false, back: false, focus: "settings-toggle"}
const GONE = {onPage: false, shown: false, back: false, focus: "settings-toggle"}

test("closing an overlay", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext()
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (!pathname.startsWith("/js/")) return route.fulfill({contentType: "text/html", body: PAGE})
    route.fulfill({contentType: "text/javascript", body: readFileSync(join(js, pathname.slice(4)), "utf8")})
  })

  const open = async () => {
    const page = await context.newPage()
    await page.goto(ORIGIN)
    await page.waitForFunction(() => window.ready)
    assert.deepEqual(await page.evaluate(() => state()), SHOWN)
    return page
  }
  const state = page => page.evaluate(() => state())

  const ways = {
    "the close button": page => page.click("#settings-close"),
    "a tap outside": page => page.evaluate(() => away()),
    Esc: page => page.keyboard.press("Escape"),
  }

  for (const [name, close] of Object.entries(ways)) {
    await t.test(`${name} closes it with no connection, and the rejoin takes it away`, async () => {
      const page = await open()
      await close(page)
      assert.deepEqual(await state(page), HIDDEN)
      await page.evaluate(() => { applied(false) })
      assert.deepEqual(await state(page), GONE)
      await page.close()
    })

    await t.test(`${name} closes one that was left behind`, async () => {
      const page = await open()
      await page.evaluate(() => serverDraws(false))
      await close(page)
      assert.deepEqual(await state(page), GONE)
      // The next one opens as usual.
      await page.evaluate(() => applied(true))
      assert.deepEqual(await state(page), SHOWN)
      await page.close()
    })
  }

  await t.test("one left behind by the close itself goes when the server has answered", async () => {
    const page = await open()
    await page.click("#settings-close")
    await page.evaluate(() => push())
    await page.evaluate(() => { serverDraws(false); answered() })
    assert.deepEqual(await state(page), GONE)
    await page.close()
  })

  await t.test("one left behind goes when the page joins again", async () => {
    const page = await open()
    await page.evaluate(() => { serverDraws(false); rejoined() })
    assert.deepEqual(await state(page), GONE)
    await page.close()
  })

  await t.test("one the server still draws is shown again", async () => {
    const page = await open()
    await page.click("#settings-close")
    await page.evaluate(() => rejoined())
    const after = await state(page)
    assert.equal(after.shown, true)
    assert.equal(after.back, true)
    await page.close()
  })
})
