// The tabs node's hook (assets/js/widget_tabs.js) in a real browser:
// Chromium, driven by playwright-core. The page stands in for LiveView: it
// draws a tabs node as the server does, mounts the hook on it, and for a
// patch copies the server's newly drawn markup onto the elements in place,
// attributes and text, as LiveView's morphdom does, and then calls the
// hook's `updated`. `run.sh tabs` in dev/screenshots checks the same on a
// real server.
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
<html><head><style>[hidden] { display: none !important; }</style></head><body>
<div id="root"></div>
<script type="module">
  import {WidgetTabs} from "/js/widget_tabs.js"

  // A tabs node as JosephWeb.WidgetComponents draws it, the default shown.
  // The second view holds a tabs node of its own.
  window.draw = ({widget = "w", def = 0, labels = ["Today", "Last 7 days"], figure = "41%"} = {}) => {
    const id = "widget-" + widget + "-body"
    const tabs = labels.map((label, i) =>
      '<button id="' + id + '-tab-' + i + '" type="button" role="tab" aria-selected="' + (i === def) +
      '" aria-controls="' + id + '-panel-' + i + '" tabindex="' + (i === def ? 0 : -1) +
      '" data-label="' + label + '">' + label + '</button>').join("")
    const inner =
      '<div id="' + id + '-1" data-store="joseph:widget-tab:' + widget + ':body-1" data-default="0">' +
      '<div role="tablist"><button id="' + id + '-1-tab-0" role="tab" aria-selected="true" tabindex="0" data-label="A">A</button>' +
      '<button id="' + id + '-1-tab-1" role="tab" aria-selected="false" tabindex="-1" data-label="B">B</button></div>' +
      '<div role="tabpanel" id="' + id + '-1-panel-0">a</div><div role="tabpanel" id="' + id + '-1-panel-1" hidden>b</div></div>'
    const panels = labels.map((label, i) =>
      '<div id="' + id + '-panel-' + i + '" role="tabpanel" tabindex="0"' + (i === def ? "" : " hidden") + '>' +
      (i === 0 ? '<span id="' + id + '-figure">' + figure + '</span>' : i === 1 ? inner : label) +
      '</div>').join("")
    return '<div id="' + id + '" data-default="' + def + '" data-store="joseph:widget-tab:' + widget + ':body">' +
      '<div id="' + id + '-list" role="tablist">' + tabs + '</div>' + panels + '</div>'
  }

  const hooks = new Map()
  const mountOne = el => {
    // LiveView copies a hook's functions onto the object it calls them on.
    const hook = Object.assign(Object.create(WidgetTabs), {el})
    hooks.set(el.id, hook)
    hook.mounted()
  }

  // Draws the widget afresh and mounts a hook on each tabs node, inner
  // ones first, as LiveView does.
  window.mount = opts => {
    const box = document.getElementById("root")
    box.innerHTML = draw(opts)
    for (const el of Array.from(box.querySelectorAll("[data-store]")).reverse()) mountOne(el)
  }

  // Copies attributes and text from the new markup onto the elements in
  // place, then calls updated on each hook.
  const morph = (from, to) => {
    for (const {name} of Array.from(from.attributes)) if (!to.hasAttribute(name)) from.removeAttribute(name)
    for (const {name, value} of Array.from(to.attributes)) if (from.getAttribute(name) !== value) from.setAttribute(name, value)
    const a = Array.from(from.childNodes), b = Array.from(to.childNodes)
    b.forEach((node, i) => {
      if (node.nodeType === 3) a[i].textContent = node.textContent
      else morph(a[i], node)
    })
  }
  window.patch = opts => {
    const box = document.getElementById("root")
    const next = document.createElement("div")
    next.innerHTML = draw(opts)
    morph(box.firstElementChild, next.firstElementChild)
    for (const el of box.querySelectorAll("[data-store]")) hooks.get(el.id).updated()
  }

  window.state = (id = "widget-w-body") => {
    const el = document.getElementById(id)
    const tabs = Array.from(el.querySelector(":scope > [role=tablist]").children)
    return {
      selected: tabs.map(t => t.getAttribute("aria-selected")),
      tabindex: tabs.map(t => t.tabIndex),
      hidden: Array.from(el.querySelectorAll(":scope > [role=tabpanel]")).map(p => p.hidden),
      focus: document.activeElement && document.activeElement.id,
    }
  }
  window.ready = true
</script>
</body></html>`

test("the tabs node's hook in a browser", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)

  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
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
  const state = id => page.evaluate(id => window.state(id), id)

  await t.test("the default shows until a tab is chosen", async () => {
    await page.evaluate(() => window.mount({def: 0}))
    assert.deepEqual(await state(), {
      selected: ["true", "false"],
      tabindex: [0, -1],
      hidden: [false, true],
      focus: "",
    })
  })

  await t.test("a click shows its view and hides the other", async () => {
    await page.click("#widget-w-body-tab-1")
    const now = await state()
    assert.deepEqual(now.selected, ["false", "true"])
    assert.deepEqual(now.tabindex, [-1, 0])
    assert.deepEqual(now.hidden, [true, false])
    assert.equal(
      await page.evaluate(() => localStorage.getItem("joseph:widget-tab:w:body")),
      "Last 7 days",
    )
  })

  await t.test("a patch from the server keeps the chosen tab and takes the new data", async () => {
    await page.evaluate(() => window.patch({def: 0, figure: "55%"}))
    const now = await state()
    assert.deepEqual(now.selected, ["false", "true"])
    assert.deepEqual(now.hidden, [true, false])
    assert.equal(await page.textContent("#widget-w-body-figure"), "55%")
  })

  await t.test("the arrow keys, Home and End move the choice and the focus", async () => {
    await page.focus("#widget-w-body-tab-1")
    await page.keyboard.press("ArrowRight")
    let now = await state()
    assert.deepEqual([now.selected, now.focus], [["true", "false"], "widget-w-body-tab-0"])
    await page.keyboard.press("ArrowLeft")
    now = await state()
    assert.deepEqual([now.selected, now.focus], [["false", "true"], "widget-w-body-tab-1"])
    await page.keyboard.press("Home")
    now = await state()
    assert.deepEqual([now.selected, now.hidden], [["true", "false"], [false, true]])
    await page.keyboard.press("End")
    now = await state()
    assert.deepEqual([now.selected, now.focus], [["false", "true"], "widget-w-body-tab-1"])
    // A key the tabs do not take does nothing.
    await page.keyboard.press("ArrowDown")
    assert.deepEqual((await state()).selected, ["false", "true"])
  })

  await t.test("a focused tab keeps the focus through a patch", async () => {
    await page.focus("#widget-w-body-tab-1")
    await page.evaluate(() => window.patch({def: 0, figure: "60%"}))
    const now = await state()
    assert.deepEqual([now.selected, now.focus], [["false", "true"], "widget-w-body-tab-1"])
  })

  await t.test("a tabs node inside a view is a choice of its own", async () => {
    await page.click("#widget-w-body-1-tab-1")
    assert.deepEqual((await state("widget-w-body-1")).selected, ["false", "true"])
    assert.deepEqual((await state()).selected, ["false", "true"])
    await page.focus("#widget-w-body-1-tab-1")
    await page.keyboard.press("Home")
    assert.deepEqual((await state("widget-w-body-1")).selected, ["true", "false"])
    assert.deepEqual((await state()).selected, ["false", "true"])
  })

  await t.test("the card drawn afresh shows the tab chosen on this device", async () => {
    await page.evaluate(() => window.mount({def: 0}))
    assert.deepEqual((await state()).hidden, [true, false])
    // Another widget's tabs keep their own choice.
    await page.evaluate(() => window.mount({widget: "v", def: 0}))
    assert.deepEqual((await state("widget-v-body")).selected, ["true", "false"])
  })

  await t.test("a tab that has gone falls back to the default", async () => {
    await page.evaluate(() => window.mount({def: 1, labels: ["Today", "This week", "Month"]}))
    assert.deepEqual((await state()).selected, ["false", "true", "false"])
  })
})
