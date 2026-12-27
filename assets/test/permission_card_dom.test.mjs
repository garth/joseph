// The card of a permission request (permission_card.js, with the style
// sheets) in a real browser: the full-screen view and the ways out of it,
// where the focus goes, that neither opening nor closing answers the
// request, and that a long command says how much of it is still below.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as ptt_dom.test.mjs does, and is skipped without either.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"
import {SETTLE_MS, firstBelow, moreText} from "../js/permission_card.js"

const root = fileURLToPath(new URL("../..", import.meta.url))
const assets = join(root, "assets")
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
const PHONE = {viewport: {width: 412, height: 915}, hasTouch: true, isMobile: true}
const DESKTOP = {viewport: {width: 1280, height: 800}}

const card = (key, lines) => `
<div id="slot-${key}" class="permission-slot"><dialog id="permission-${key}" class="permission-card glass glass-card glass-warm" aria-labelledby="permission-${key}-title">
  <div class="permission-head" style="display:flex">
    <div id="permission-${key}-title" style="flex:1">wants to use Bash</div>
    <button type="button" id="expand-${key}" data-permission-expand aria-label="Show this request full screen">F</button>
    <button type="button" id="collapse-${key}" data-permission-collapse aria-label="Close full screen without answering">X</button>
  </div>
  <div id="scroll-${key}" data-permission-scroll tabindex="0" role="region" aria-label="What it asks for" class="permission-scroll"><div>
    <pre class="exact" data-exact="numbered" style="--exact-digits:2;margin:0;font-family:monospace;font-size:12px">${lines
      .map(line => `<span class="exact-line">${line}</span>`)
      .join("")}</pre>
  </div></div>
  <p id="more-${key}" data-permission-more class="permission-more" hidden></p>
  <div class="permission-foot">
    <button type="button" id="allow-${key}" class="glass-btn" data-permission-answer>Allow</button>
    <button type="button" id="deny-${key}" class="glass-btn" data-permission-answer>Deny</button>
  </div>
</dialog></div>`

// As PermissionComponents draws a word that a browser might break.
const word = text => `<span class="exact-word">${text}</span>`
const WORDS = `rm -rf aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ${word("/srv/website/dist")} ${word("/x".repeat(80))} end`

const LONG = Array.from({length: 60}, (_, n) => `    echo line ${n + 1}`)

const PAGE = `<!doctype html>
<html><head><meta name="viewport" content="width=device-width">
<link rel="stylesheet" href="/css/glass.css"><link rel="stylesheet" href="/css/app.css">
<style>* { box-sizing: border-box } body { margin: 0 } button { min-height: 40px }</style></head><body>
<div id="messages" tabindex="-1">Messages</div>
<div class="permissions-stack" style="overflow-y:auto">${card("long", LONG)}${card("short", ["ls", "", "x".repeat(400), WORDS])}</div>
<script type="module">
  const {PermissionCard} = await import("/js/permission_card.js")
  window.answers = []
  window.hooks = {}
  // LiveView hears a click on the window, after the hook's own listeners.
  window.addEventListener("click", event => {
    const button = event.target.closest("[data-permission-answer]")
    if (button) window.answers.push(button.id)
  })
  for (const el of document.querySelectorAll("dialog")) {
    const hook = Object.create(PermissionCard)
    hook.el = el
    hook.js = () => ({ignoreAttributes() {}})
    hook.mounted()
    window.hooks[el.id] = hook
  }
  // As LiveView does when a request is settled.
  window.take = key => {
    const el = document.getElementById("permission-" + key)
    el.parentElement.remove()
    window.hooks[el.id].destroyed()
  }
  window.ready = true
</script>
</body></html>`

let shared = null

async function open(t, options) {
  if (!shared) {
    const {chromium} = await import(pathToFileURL(driver).href)
    shared = await chromium.launch({executablePath: chrome})
  }
  const context = await shared.newContext({...options, reducedMotion: "reduce"})
  t.after(() => context.close())
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = join(assets, pathname)
    if (/^\/(js|css)\//.test(pathname) && existsSync(file)) {
      const contentType = pathname.endsWith(".css") ? "text/css" : "text/javascript"
      return route.fulfill({contentType, body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  // A card that has just come takes no answer.
  await settled(page)
  return page
}

const isOpen = (page, key = "long") => page.evaluate(k => document.getElementById(`permission-${k}`).open, key)
const focused = page => page.evaluate(() => document.activeElement.id)
const answers = page => page.evaluate(() => window.answers)
const settled = page => page.waitForTimeout(SETTLE_MS + 60)
const inView = (page, selector) =>
  page.evaluate(s => {
    const box = document.querySelector(s).getBoundingClientRect()
    return box.height > 0 && box.top >= 0 && box.bottom <= innerHeight && box.left >= 0 && box.right <= innerWidth
  }, selector)

test.after(() => shared?.close())

test("the first line below an edge is found, and said in words", () => {
  const bottoms = [10, 20, 30, 40]
  const bottom = i => bottoms[i]
  assert.equal(firstBelow(4, bottom, 5), 0)
  assert.equal(firstBelow(4, bottom, 20), 2)
  assert.equal(firstBelow(4, bottom, 40), 4)
  assert.equal(firstBelow(0, bottom, 0), 0)

  assert.equal(moreText({scrolls: false, atEnd: true, lines: 0}), null)
  assert.equal(moreText({scrolls: true, atEnd: true, lines: 0}), "End of the request")
  assert.equal(moreText({scrolls: true, atEnd: false, lines: 1}), "↓ 1 more line below")
  assert.equal(moreText({scrolls: true, atEnd: false, lines: 12}), "↓ 12 more lines below")
  assert.equal(moreText({scrolls: true, atEnd: false, lines: 0}), "↓ More below")

  const part = {part: 1, parts: 3}
  assert.equal(moreText({scrolls: true, atEnd: true, lines: 0, ...part}), "End of part 1 of 3")
  assert.equal(moreText({scrolls: false, atEnd: true, lines: 0, ...part}), "End of part 1 of 3")
  assert.equal(moreText({scrolls: true, atEnd: false, lines: 2, ...part}), "↓ 2 more lines below in part 1 of 3")
  assert.equal(moreText({scrolls: true, atEnd: true, lines: 0, part: 3, parts: 3}), "End of the request")
})

for (const [name, options] of [["a phone", PHONE], ["a phone on its side", {...PHONE, viewport: {width: 915, height: 412}}], ["a desktop", DESKTOP]]) {
  test(`on ${name} the card shows the command and its buttons, and opens full screen`, {skip}, async t => {
    const page = await open(t, options)
    assert.equal(await isOpen(page), false)
    assert.ok(await inView(page, "#allow-long"), "Allow is in view")
    assert.ok(await inView(page, "#deny-long"), "Deny is in view")
    assert.ok(await inView(page, "#scroll-long .exact-line"), "the first line is in view")
    assert.match(await page.textContent("#more-long"), /^↓ \d+ more lines below$/)

    await page.click("#expand-long")
    assert.equal(await isOpen(page), true)
    assert.ok(await inView(page, "#allow-long"))
    assert.ok(await inView(page, "#deny-long"))
    assert.ok(await inView(page, "#collapse-long"))
    const share = await page.evaluate(() => {
      const box = document.getElementById("permission-long").getBoundingClientRect()
      return (box.width * box.height) / (innerWidth * innerHeight)
    })
    assert.ok(share > (options === DESKTOP ? 0.8 : 0.85), `it fills the screen: ${share}`)

    // The last line can be reached, and the strip says so.
    await page.evaluate(() => (document.getElementById("scroll-long").scrollTop = 1e6))
    await page.waitForFunction(() => {
      const more = document.getElementById("more-long")
      return more.hidden || more.textContent === "End of the request"
    })
    assert.ok(await inView(page, "#scroll-long .exact-line:last-child"))
    assert.deepEqual(await answers(page), [])
  })
}

test("the focus goes to the request, stays in the view, and comes back", {skip}, async t => {
  const page = await open(t, DESKTOP)
  await page.focus("#expand-long")
  await page.keyboard.press("Enter")
  assert.equal(await isOpen(page), true)
  assert.equal(await focused(page), "scroll-long")

  const order = []
  for (let i = 0; i < 4; i++) {
    await page.keyboard.press("Tab")
    order.push(await focused(page))
  }
  assert.deepEqual(order, ["allow-long", "deny-long", "collapse-long", "scroll-long"])
  await page.keyboard.press("Shift+Tab")
  assert.equal(await focused(page), "collapse-long")

  await page.keyboard.press("Escape")
  assert.equal(await isOpen(page), false)
  assert.equal(await focused(page), "expand-long")
  assert.deepEqual(await answers(page), [])
})

test("the button, Escape and a click beside it close the view and answer nothing", {skip}, async t => {
  const page = await open(t, DESKTOP)
  const ways = [
    () => page.click("#collapse-long"),
    () => page.keyboard.press("Escape"),
    () => page.mouse.click(5, 5),
  ]
  for (const close of ways) {
    await page.click("#expand-long")
    assert.equal(await isOpen(page), true)
    await close()
    assert.equal(await isOpen(page), false)
  }
  assert.deepEqual(await answers(page), [])
})

test("a press on an answer just after the view changed does nothing", {skip}, async t => {
  const page = await open(t, PHONE)
  await page.evaluate(() => {
    document.getElementById("expand-long").click()
    document.getElementById("allow-long").click()
  })
  assert.deepEqual(await answers(page), [])
  assert.equal(await isOpen(page), true)

  await page.evaluate(() => {
    document.getElementById("collapse-long").click()
    document.getElementById("allow-long").click()
  })
  assert.deepEqual(await answers(page), [])

  await settled(page)
  await page.tap("#allow-long")
  assert.deepEqual(await answers(page), ["allow-long"])
})

test("the answers look disabled while they take no press, and keep the focus and their place", {skip}, async t => {
  const page = await open(t, DESKTOP)
  const look = () => page.evaluate(() =>
    [...document.querySelectorAll("[data-permission-answer]")].map(button => {
      const {x, y, width, height} = button.getBoundingClientRect()
      return {off: button.getAttribute("aria-disabled"), opacity: getComputedStyle(button).opacity, box: [x, y, width, height]}
    }))
  // First, since it scrolls the page.
  await page.focus("#deny-short")
  const before = await look()
  assert.ok(before.every(({off, opacity}) => off === null && opacity === "1"))

  // Every card's buttons, for as long as the last change asks for.
  const during = await page.evaluate(async () => {
    const seen = []
    const note = () => seen.push([...document.querySelectorAll("[data-permission-answer]")].every(
      button => button.ariaDisabled === "true"))
    document.getElementById("allow-long").click()
    note()
    await new Promise(done => setTimeout(done, 300))
    window.hooks["permission-long"].destroyed()
    note()
    await new Promise(done => setTimeout(done, 300))
    note()
    return seen
  })
  assert.deepEqual(during, [true, true, true])
  assert.equal(await focused(page), "deny-short")
  const held = await look()
  assert.ok(held.every(({opacity}) => opacity === "0.5"))
  assert.deepEqual(held.map(({box}) => box), before.map(({box}) => box))

  await settled(page)
  assert.deepEqual(await look(), before)
  await page.keyboard.press("Enter")
  assert.deepEqual(await answers(page), ["allow-long", "deny-short"])
})

test("an answer in the full view is sent once and closes it", {skip}, async t => {
  const page = await open(t, PHONE)
  await page.tap("#expand-long")
  await settled(page)
  await page.tap("#deny-long")
  await page.waitForFunction(() => !document.getElementById("permission-long").open)
  assert.deepEqual(await answers(page), ["deny-long"])
})

test("a card taken away while it is open leaves the focus on the next request", {skip}, async t => {
  const page = await open(t, DESKTOP)
  const remove = key => page.evaluate(k => window.take(k), key)

  // #messages comes before the requests on the page.
  await page.click("#expand-long")
  await remove("long")
  assert.equal(await focused(page), "expand-short")
  await remove("short")
  assert.equal(await focused(page), "messages")
})

for (const taken of ["at once", "after a while"]) {
  test(`a second tap never answers the request that comes under the finger, taken ${taken}`, {skip}, async t => {
    const page = await open(t, PHONE)
    const second = await page.evaluate(async taken => {
      const press = id => document.getElementById(id).click()
      press("allow-long")
      if (taken === "after a while") await new Promise(done => setTimeout(done, 700))
      window.take("long")
      press("allow-short")
      return window.answers
    }, taken)
    assert.deepEqual(second, ["allow-long"])

    await settled(page)
    await page.tap("#allow-short")
    assert.deepEqual(await answers(page), ["allow-long", "allow-short"])
  })
}

test("two real taps in one place answer one request", {skip}, async t => {
  const page = await open(t, PHONE)
  await page.evaluate(() => {
    // The first card goes at once, and the second is moved to where it was.
    window.addEventListener("click", event => {
      if (event.target.closest("#allow-long")) {
        const box = document.getElementById("allow-long").getBoundingClientRect()
        window.take("long")
        const next = document.getElementById("allow-short")
        next.style.cssText = `position:fixed;left:${box.left}px;top:${box.top}px;width:${box.width}px;height:${box.height}px`
      }
    })
  })
  const box = await page.locator("#allow-long").boundingBox()
  const [x, y] = [box.x + box.width / 2, box.y + box.height / 2]
  await page.touchscreen.tap(x, y)
  await page.touchscreen.tap(x, y)
  assert.deepEqual(await answers(page), ["allow-long"])
})

test("a key held on an answer presses it once", {skip}, async t => {
  const page = await open(t, DESKTOP)
  await page.focus("#allow-long")
  await page.keyboard.down("Enter")
  await settled(page)
  await page.keyboard.down("Enter")
  await page.keyboard.down("Enter")
  await page.keyboard.up("Enter")
  assert.deepEqual(await answers(page), ["allow-long"])
})

test("a card taken away in the full view leaves no height behind", {skip}, async t => {
  const page = await open(t, DESKTOP)
  await page.click("#expand-long")
  const height = () => page.evaluate(() => window.slot.style.height)
  await page.evaluate(() => (window.slot = document.getElementById("slot-long")))
  assert.notEqual(await height(), "")
  await page.evaluate(() => {
    document.getElementById("permission-long").remove()
    window.hooks["permission-long"].destroyed()
  })
  assert.equal(await height(), "")
})

test("another part of a long request starts at its top and takes no answer at once", {skip}, async t => {
  const page = await open(t, PHONE)
  const look = await page.evaluate(async () => {
    const scroll = document.getElementById("scroll-long")
    const body = scroll.firstElementChild
    const more = document.getElementById("more-long")
    const wait = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))
    body.dataset.permissionParts = "2"
    body.dataset.permissionPart = "1"
    body.querySelector("pre").append(document.createElement("i"))
    await wait()
    scroll.scrollTop = 1e6
    await wait()
    const end = more.textContent

    body.dataset.permissionPart = "2"
    await wait()
    document.getElementById("allow-long").click()
    return {end, top: scroll.scrollTop, start: more.textContent, answers: window.answers}
  })
  assert.equal(look.end, "End of part 1 of 2")
  assert.equal(look.top, 0)
  assert.match(look.start, /^↓ \d+ more lines below in part 2 of 2$/)
  assert.deepEqual(look.answers, [])
})

test("letters keep their stored order, and spaces their width", {skip}, async t => {
  const page = await open(t, PHONE)
  const look = await page.evaluate(() => {
    const at = (node, i) => {
      const range = document.createRange()
      range.setStart(node, i)
      range.setEnd(node, i + 1)
      return range.getBoundingClientRect()
    }
    const hebrew = "\u05d0\u05d1\u05d2 123"
    const inOrder = node =>
      [...node.data].every((_, i) => i === 0 || at(node, i).left >= at(node, i - 1).left - 0.5)
    const box = document.createElement("div")
    box.innerHTML = `
      <pre class="exact" data-exact="single"><span class="exact-line">${hebrew}</span><span
        class="exact-line"><span class="exact-word">${hebrew}</span></span></pre>
      <pre class="exact" data-exact="diff"><span class="exact-line"><span class="exact-sign">+</span>${hebrew}</span></pre>
      <code class="exact-inline">${hebrew}</code>
      <code class="exact-inline" id="two">a  b</code>`
    document.body.append(box)
    const walk = document.createTreeWalker(box, NodeFilter.SHOW_TEXT)
    const orders = []
    while (walk.nextNode()) if (walk.currentNode.data === hebrew) orders.push(inOrder(walk.currentNode))
    const two = document.getElementById("two").firstChild
    return {orders, spaces: [at(two, 1).width, at(two, 2).width]}
  })
  assert.deepEqual(look.orders, [true, true, true, true])
  assert.ok(look.spaces[1] > 1 && Math.abs(look.spaces[0] - look.spaces[1]) < 0.5, `${look.spaces}`)
})

test("a blank line keeps its row and a long line wraps with arrows, not to the side", {skip}, async t => {
  const page = await open(t, PHONE)
  const shape = await page.evaluate(() => {
    const scroll = document.getElementById("scroll-short")
    const lines = [...scroll.querySelectorAll(".exact-line")]
    return {
      heights: lines.map(line => line.getBoundingClientRect().height),
      arrows: lines.map(line => parseFloat(getComputedStyle(line, "::after").height)),
      sideways: scroll.scrollWidth - scroll.clientWidth,
      selected: (() => {
        const range = document.createRange()
        range.selectNodeContents(lines[0])
        return range.toString()
      })(),
    }
  })
  const [one, blank, long] = shape.heights
  assert.equal(blank, one)
  assert.ok(long > one * 3, `the long line has several rows: ${long}`)
  assert.equal(shape.arrows[0], 0)
  assert.ok(Math.abs(shape.arrows[2] - (long - one)) < 1.5)
  assert.ok(shape.sideways <= 1)
  assert.equal(shape.selected, "ls")
})

test("a row ends at a space, and a word that fits a row is never broken", {skip}, async t => {
  const page = await open(t, PHONE)
  const shape = await page.evaluate(() => {
    const line = [...document.querySelectorAll("#scroll-short .exact-line")].at(-1)
    const row = parseFloat(getComputedStyle(line).lineHeight)
    const left = line.getBoundingClientRect().left + parseFloat(getComputedStyle(line).paddingLeft)
    getSelection().selectAllChildren(line)
    return {
      rows: [...line.querySelectorAll(".exact-word")].map(word => {
        const box = word.getBoundingClientRect()
        return {rows: box.height / row, indent: box.left - left}
      }),
      lineRows: line.getBoundingClientRect().height / row,
      copied: getSelection().toString(),
      text: line.textContent,
    }
  })
  const [short, long] = shape.rows
  assert.ok(Math.abs(short.rows - 1) < 0.1, `the short word has one row: ${short.rows}`)
  assert.ok(Math.abs(short.indent) < 1, "the short word went to the next row whole")
  assert.ok(long.rows > 2.9 && Math.abs(long.indent) < 1, "the long word starts a row and has several")
  // Every row is one row high, so the arrows stay beside them.
  assert.ok(Math.abs(shape.lineRows - Math.round(shape.lineRows)) < 0.1, `${shape.lineRows} rows`)
  assert.equal(shape.copied, shape.text)
})

test("a terminal that opens under a request takes the focus and leaves the page where it is", {skip}, async t => {
  const page = await open(t, PHONE)
  const look = await page.evaluate(async () => {
    const {openInPlace} = await import("/js/open_in_place.js")
    const screen = document.createElement("div")
    screen.tabIndex = 0
    screen.style.cssText = "margin-top: 1500px; height: 400px"
    document.body.append(screen)
    // As ghostty-web's open() does.
    const term = {
      open(element) {
        element.focus()
        setTimeout(() => element.focus(), 0)
      },
    }
    const wait = () => new Promise(done => setTimeout(done, 50))
    openInPlace(term, screen)
    await wait()
    const opened = {y: scrollY, focused: document.activeElement === screen}
    // Later the focus brings the terminal into view as usual.
    screen.blur()
    screen.focus()
    await wait()
    return {opened, later: scrollY}
  })
  assert.deepEqual(look.opened, {y: 0, focused: true})
  assert.ok(look.later > 0, "a later focus scrolls to the terminal")
})
