// The confirmation dialog (assets/js/confirm_dialog.js) in a real browser:
// Chromium, driven by playwright-core, with phoenix_html's own script from
// deps, which is what asks with window.confirm() for data-confirm. The page
// stands in for LiveView: listeners on the window, added after
// phoenix_html's as LiveView's are, write down each phx-click, each click
// away from an overlay, each Escape a phx-window-keydown would hear and
// each form submitted, with the button that submitted it.
//
// It needs playwright-core in dev/screenshots/node_modules (run.sh there
// installs it, or `npm install --prefix dev/screenshots`), a Chromium
// (CHROMIUM_PATH, or the newest in ~/.cache/ms-playwright) and the
// project's deps (`mix deps.get`). Without any of them it is skipped,
// saying why.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const js = join(root, "assets", "js")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")
const phoenixHtml = join(root, "deps", "phoenix_html", "priv", "static", "phoenix_html.js")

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
    : !existsSync(phoenixHtml)
      ? "deps/phoenix_html is missing; run mix deps.get"
      : false

const ORIGIN = "http://joseph.test"

// The dialog as JosephComponents.confirm_dialog/1 draws it, without the
// icons and the styles.
const PAGE = `<!doctype html>
<html><head><style>[hidden] { display: none !important; }</style></head><body>
<main>
  <button id="reset" type="button" phx-click="new_conversation"
    data-confirm="Reset the conversation?"
    data-confirm-detail="Joseph starts afresh, and this one is kept in History. Tasks carry on."
    data-confirm-action="Reset" data-confirm-tone="danger"><span id="reset-icon">↻</span> Reset</button>
  <button id="move" type="button" phx-click="set_zone" data-confirm="Move it?">Move</button>
  <button id="plain" type="button" phx-click="plain">Plain</button>
  <button id="merge" type="button" phx-click="need_action" phx-value-decision="p@1;1"
    data-confirm="Merge them?" data-confirm-detail="songs #1">Merge</button>
  <section id="overlay" phx-click-away="close_overlay">
    <form id="password-form">
      <input name="password" value="secret">
      <button id="remove" type="submit" name="remove" value="true"
        data-confirm="Remove the password?" data-confirm-action="Remove password"
        data-confirm-tone="danger">Remove password</button>
    </form>
  </section>
</main>
<div id="copy-toast" role="status"></div>
<dialog id="confirm-dialog" role="alertdialog" aria-modal="true" aria-labelledby="confirm-dialog-title" data-tone="default">
  <h2 id="confirm-dialog-title" data-confirm-dialog-title>Are you sure?</h2>
  <p id="confirm-dialog-detail" data-confirm-dialog-detail hidden></p>
  <div>
    <button type="button" id="confirm-dialog-cancel" data-confirm-dialog-cancel>Cancel</button>
    <button type="button" id="confirm-dialog-confirm" data-confirm-dialog-confirm class="glass-btn-primary">OK</button>
  </div>
</dialog>
<script src="/phoenix_html.js"></script>
<script type="module">
  import {installConfirmDialog} from "/js/confirm_dialog.js"
  installConfirmDialog(document.getElementById("confirm-dialog"))

  // LiveView, after phoenix_html.
  window.pushed = []
  window.addEventListener("click", e => {
    const away = document.getElementById("overlay")
    if (!away.contains(e.target)) pushed.push("close_overlay")
    const target = e.target.closest && e.target.closest("[phx-click]")
    const decision = target?.getAttribute("phx-value-decision")
    if (target) pushed.push(target.getAttribute("phx-click") + (decision ? ":" + decision : ""))
  })
  window.addEventListener("keydown", e => { if (e.key === "Escape") pushed.push("window_escape") })
  document.getElementById("password-form").addEventListener("submit", e => {
    e.preventDefault()
    pushed.push("submit:" + (e.submitter ? e.submitter.name + "=" + e.submitter.value : "none"))
  })
  window.state = () => {
    const dialog = document.getElementById("confirm-dialog")
    const confirm = document.getElementById("confirm-dialog-confirm")
    const detail = document.getElementById("confirm-dialog-detail")
    return {
      open: dialog.open,
      tone: dialog.dataset.tone,
      title: document.getElementById("confirm-dialog-title").textContent,
      detail: detail.hidden ? null : detail.textContent,
      describedby: dialog.getAttribute("aria-describedby"),
      action: confirm.textContent,
      destructive: confirm.classList.contains("glass-btn-destructive"),
      dismiss: document.getElementById("confirm-dialog-cancel").textContent,
      focus: document.activeElement && document.activeElement.id,
      pushed: pushed.slice(),
    }
  }
  window.ready = true
</script>
</body></html>`

test("the confirmation dialog in a browser", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)

  // Any native box is a failure; it is dismissed so the test goes on.
  const native = []
  page.on("dialog", dialog => {
    native.push(dialog.message())
    dialog.dismiss()
  })

  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname === "/phoenix_html.js") {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(phoenixHtml, "utf8")})
    }
    if (pathname.startsWith("/js/")) {
      const file = join(js, pathname.slice(4))
      if (existsSync(file)) {
        return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
      }
    }
    return route.fulfill({status: 404, body: ""})
  })

  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => { window.pushed.length = 0 })

  await t.test("a click opens the dialog in place of the browser's box", async () => {
    await page.click("#reset")
    const now = await state()
    assert.equal(now.open, true)
    assert.equal(now.title, "Reset the conversation?")
    assert.equal(now.detail, "Joseph starts afresh, and this one is kept in History. Tasks carry on.")
    assert.equal(now.describedby, "confirm-dialog-detail")
    assert.equal(now.action, "Reset")
    assert.equal(now.dismiss, "Cancel")
    assert.equal(now.tone, "danger")
    assert.equal(now.destructive, true)
    // Something that cannot be undone starts on the button that does nothing.
    assert.equal(now.focus, "confirm-dialog-cancel")
    // Nothing reached LiveView, not even a click away from the overlay.
    assert.deepEqual(now.pushed, [])
    assert.deepEqual(native, [])
  })

  await t.test("Tab and Shift+Tab stay among the dialog's buttons", async () => {
    await page.keyboard.press("Tab")
    assert.equal((await state()).focus, "confirm-dialog-confirm")
    await page.keyboard.press("Tab")
    assert.equal((await state()).focus, "confirm-dialog-cancel")
    await page.keyboard.press("Shift+Tab")
    assert.equal((await state()).focus, "confirm-dialog-confirm")
  })

  await t.test("Cancel closes it, does nothing and gives the focus back", async () => {
    await page.click("#confirm-dialog-cancel")
    const now = await state()
    assert.equal(now.open, false)
    assert.equal(now.focus, "reset")
    assert.deepEqual(now.pushed, [])
  })

  await t.test("Escape closes it, and the window's own Escape never hears", async () => {
    await page.click("#reset")
    await page.keyboard.press("Escape")
    const now = await state()
    assert.equal(now.open, false)
    assert.equal(now.focus, "reset")
    assert.deepEqual(now.pushed, [])
  })

  await t.test("a click on the dimmed page beside it closes it", async () => {
    await page.click("#reset")
    await page.mouse.click(2, 2)
    const now = await state()
    assert.equal(now.open, false)
    assert.deepEqual(now.pushed, [])
  })

  await t.test("the confirm button lets the click through, once", async () => {
    // A click on the icon inside the button asks about the button.
    await page.click("#reset-icon")
    assert.equal((await state()).open, true)
    await page.click("#confirm-dialog-confirm")
    const now = await state()
    assert.equal(now.open, false)
    assert.equal(now.focus, "reset")
    // The click lands on the button itself, outside the overlay, as the
    // browser box's OK let it.
    assert.deepEqual(now.pushed, ["close_overlay", "new_conversation"])
    await clear()
  })

  await t.test("Enter on a focused confirm button goes ahead too", async () => {
    await page.click("#move")
    const asked = await state()
    // A question that destroys nothing starts on its confirm button, as
    // the browser box did, with the box's own words.
    assert.equal(asked.focus, "confirm-dialog-confirm")
    assert.equal(asked.action, "OK")
    assert.equal(asked.destructive, false)
    assert.equal(asked.tone, "default")
    assert.equal(asked.detail, null)
    assert.equal(asked.describedby, null)
    await page.keyboard.press("Enter")
    assert.deepEqual((await state()).pushed, ["close_overlay", "set_zone"])
    await clear()
  })

  await t.test("a submit button submits its form, with its name and value, only on confirm", async () => {
    await page.click("#remove")
    await page.click("#confirm-dialog-cancel")
    assert.deepEqual((await state()).pushed, [])
    await page.click("#remove")
    await page.click("#confirm-dialog-confirm")
    assert.deepEqual((await state()).pushed, ["submit:remove=true"])
    await clear()
  })

  await t.test("an element without data-confirm is not asked about", async () => {
    await page.click("#plain")
    const now = await state()
    assert.equal(now.open, false)
    assert.deepEqual(now.pushed, ["close_overlay", "plain"])
    await clear()
  })

  // Review of PR #284, finding 2.
  await t.test("the click stands for what the dialog listed, whatever the page has now", async () => {
    await page.click("#merge")
    await page.evaluate(() => {
      const button = document.getElementById("merge")
      button.setAttribute("phx-value-decision", "p@2;1")
      button.setAttribute("data-confirm-detail", "songs #2")
    })
    assert.equal((await state()).detail, "songs #1")
    await page.click("#confirm-dialog-confirm")
    assert.deepEqual((await state()).pushed, ["close_overlay", "need_action:p@1;1"])
    assert.equal(await page.getAttribute("#merge", "phx-value-decision"), "p@2;1")
    await clear()
  })

  await t.test("a button that went meanwhile sends nothing, and the page says so", async () => {
    await page.click("#merge")
    await page.evaluate(() => document.getElementById("merge").remove())
    await page.click("#confirm-dialog-confirm")
    assert.deepEqual((await state()).pushed, [])
    assert.match(await page.textContent("#copy-toast"), /^Not sent: the row changed/)
  })

  await t.test("the browser's own box never showed", () => {
    assert.deepEqual(native, [])
  })
})
