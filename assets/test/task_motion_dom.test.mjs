// The task list's motion hook (assets/js/task_motion.js) in a real browser:
// Chromium, driven by playwright-core. The page stands in for LiveView: a
// patch takes every item of the stream out and puts back the ones it
// keeps, in the new order, as LiveView does when it resets a stream, and
// then calls the hook's `updated`.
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
<html><head><style>
  #tasks > * { height: 60px; }
  #tasks > :not(:last-child) { margin-bottom: 8px; }
  [data-motion-skip] { display: none; }
</style></head><body>
<div id="copy-toast" role="status"></div>
<h2 id="hidden" style="visibility: hidden" tabindex="-1">Hidden</h2>
<h2 id="outside" tabindex="-1">Outside</h2>
<div id="tasks" data-motion="on"><div id="tasks-empty" data-motion-skip>No tasks yet.</div></div>
<script type="module">
  import {TaskMotion} from "/js/task_motion.js"
  const list = document.getElementById("tasks")

  // An item is "id" or "id:group"; a card has a button inside.
  function make(spec) {
    const [id, group] = spec.split(":")
    const el = document.createElement("div")
    el.id = id
    if (group) el.dataset.group = group
    el.innerHTML = '<button id="' + id + '-button">' + id + '</button>'
    return el
  }

  function place(specs) {
    for (const el of Array.from(list.children)) {
      if (el.hasAttribute("data-phx-stream")) el.remove()
    }
    for (const spec of specs) {
      const [id, group] = spec.split(":")
      const el = window.kept.get(id) || make(spec)
      if (group) el.dataset.group = group
      el.setAttribute("data-phx-stream", "0")
      window.kept.set(id, el)
      list.appendChild(el)
    }
    for (const id of Array.from(window.kept.keys())) {
      if (!specs.some(spec => spec.split(":")[0] === id)) window.kept.delete(id)
    }
  }

  window.kept = new Map()
  // The answers that reach LiveView, which listens on the window.
  window.sent = []
  window.addEventListener("click", ({target}) => {
    if (target.matches("[phx-click='react'], [data-need-send]")) window.sent.push(target.id)
  })
  // LiveView copies a hook's functions onto the object it calls them on.
  window.hook = Object.assign(Object.create(TaskMotion), {el: list})
  window.load = (specs) => {
    place(specs)
    window.hook.mounted()
  }
  window.patch = (specs) => {
    place(specs)
    window.hook.updated()
  }
  // The ids of the list's children in order, ghosts as "ghost".
  window.order = () =>
    Array.from(list.children)
      .filter(el => !el.hasAttribute("data-motion-skip"))
      .map(el => (el.hasAttribute("data-ghost") ? "ghost" : el.id))
  window.moving = () =>
    document.getAnimations().map(a => [a.id, a.effect.target.hasAttribute("data-ghost") ? "ghost" : a.effect.target.id])
  window.ready = true
</script>
</body></html>`

test("the task list's motion in a browser", {skip}, async t => {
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

  const fresh = async (specs, motion = "on") => {
    await page.emulateMedia({reducedMotion: "no-preference"})
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
    await page.evaluate(m => (document.getElementById("tasks").dataset.motion = m), motion)
    await page.evaluate(specs => window.load(specs), specs)
  }
  const patch = specs => page.evaluate(specs => window.patch(specs), specs)
  const order = () => page.evaluate(() => window.order())
  const moving = () => page.evaluate(() => window.moving())
  // Waits until every animation has ended and the page has been drawn
  // again. A fixed time was too short on a busy machine.
  const settle = async () => {
    await page.waitForFunction(() => document.getAnimations().length === 0)
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
  }

  await t.test("the first load moves nothing", async () => {
    await fresh(["h-active", "a:active", "b:active"])
    assert.deepEqual(await moving(), [])
  })

  await t.test("a new task grows in", async () => {
    await fresh(["h-active", "a:active"])
    await patch(["h-active", "new:active", "a:active"])
    assert.deepEqual(await moving(), [["task-enter", "new"]])
    assert.deepEqual(await order(), ["h-active", "new", "a"])
  })

  await t.test("a task that leaves shrinks away as an inert ghost where it was", async () => {
    await fresh(["h-finished", "a:finished", "b:finished", "c:finished"])
    await patch(["h-finished", "a:finished", "c:finished"])
    assert.deepEqual(await order(), ["h-finished", "a", "ghost", "c"])
    assert.deepEqual(await moving(), [["task-leave", "ghost"]])

    const ghost = await page.evaluate(() => {
      const el = document.querySelector("[data-ghost]")
      return {
        hidden: el.getAttribute("aria-hidden"),
        inert: el.inert,
        ids: el.querySelectorAll("[id]").length,
        stream: el.hasAttribute("data-phx-stream"),
      }
    })
    assert.deepEqual(ghost, {hidden: "true", inert: true, ids: 0, stream: false})

    await settle()
    assert.deepEqual(await order(), ["h-finished", "a", "c"])
  })

  await t.test("a patch that changes nothing keeps a ghost in its place", async () => {
    await fresh(["h-finished", "a:finished", "b:finished", "c:finished"])
    await patch(["h-finished", "a:finished", "c:finished"])
    // LiveView puts every kept item back at the end, after the ghost.
    await patch(["h-finished", "a:finished", "c:finished"])
    assert.deepEqual(await order(), ["h-finished", "a", "ghost", "c"])
    assert.deepEqual(await moving(), [["task-leave", "ghost"]])
  })

  await t.test("ghosts that share a place keep their order", async () => {
    await fresh(["h-active", "a:active", "b:active", "h-finished", "c:finished"])
    await patch(["h-finished", "c:finished"])
    const first = await page.evaluate(() =>
      Array.from(document.querySelectorAll("[data-ghost]")).map(el => el.textContent),
    )
    assert.deepEqual(first, ["h-active", "a", "b"])
    await patch(["h-finished", "c:finished"])
    const again = await page.evaluate(() =>
      Array.from(document.querySelectorAll("[data-ghost]")).map(el => el.textContent),
    )
    assert.deepEqual(again, ["h-active", "a", "b"])
    assert.deepEqual(await order(), ["ghost", "ghost", "ghost", "h-finished", "c"])
  })

  await t.test("the last items leave in order at the end", async () => {
    await fresh(["h-finished", "a:finished", "b:finished", "c:finished"])
    await patch(["h-finished", "a:finished"])
    const ghosts = await page.evaluate(() =>
      Array.from(document.querySelectorAll("[data-ghost]")).map(el => el.textContent),
    )
    assert.deepEqual(ghosts, ["b", "c"])
    assert.deepEqual(await order(), ["h-finished", "a", "ghost", "ghost"])
  })

  await t.test("a task moving to another group leaves its old place and grows into the new", async () => {
    await fresh(["h-active", "a:active", "b:active", "h-finished", "c:finished"])
    await patch(["h-active", "b:active", "h-finished", "a:finished", "c:finished"])
    assert.deepEqual(await order(), ["h-active", "ghost", "b", "h-finished", "a", "c"])
    assert.deepEqual((await moving()).sort(), [["task-enter", "a"], ["task-leave", "ghost"]])
  })

  await t.test("a re-sort within a group moves nothing", async () => {
    await fresh(["h-paused", "a:paused", "b:paused"])
    await patch(["h-paused", "b:paused", "a:paused"])
    assert.deepEqual(await moving(), [])
    assert.deepEqual(await order(), ["h-paused", "b", "a"])
  })

  await t.test("a change the server says is a redraw moves nothing", async () => {
    await fresh(["h-active", "a:active"], "off")
    await patch(["h-finished", "x:finished"])
    assert.deepEqual(await moving(), [])
    assert.deepEqual(await order(), ["h-finished", "x"])
  })

  await t.test("reduced motion moves nothing", async () => {
    await fresh(["h-active", "a:active", "b:active"])
    await page.emulateMedia({reducedMotion: "reduce"})
    await patch(["h-active", "b:active", "new:active"])
    assert.deepEqual(await moving(), [])
    assert.deepEqual(await order(), ["h-active", "b", "new"])
  })

  await t.test("the focus stays on a card that moves", async () => {
    await fresh(["h-active", "a:active", "b:active", "h-finished", "c:finished"])
    await page.focus("#a-button")
    await patch(["h-active", "b:active", "h-finished", "a:finished", "c:finished"])
    assert.equal(await page.evaluate(() => document.activeElement.id), "a-button")
  })

  await t.test("the focus is not taken back once the reader has moved it", async () => {
    await fresh(["h-active", "a:active", "b:active"])
    await page.focus("#a-button")
    await page.evaluate(() => document.activeElement.blur())
    await page.waitForTimeout(50)
    await patch(["h-active", "b:active", "a:active"])
    assert.equal(await page.evaluate(() => document.activeElement === document.body), true)
  })

  // The "Needs you" group has `data-keep-focus`: a row that is answered,
  // here or elsewhere, leaves with the focus in it.
  const keeping = async specs => {
    await fresh([])
    await page.evaluate(() => (document.getElementById("tasks").dataset.keepFocus = "hidden outside"))
    await page.evaluate(specs => window.load(specs), specs)
  }
  const focused = () => page.evaluate(() => document.activeElement.id || document.activeElement.tagName)

  await t.test("the focus of a row that left goes to the next one, then back up", async () => {
    await keeping(["heading", "a", "b", "c"])
    await page.focus("#b-button")
    await patch(["heading", "a", "c"])
    assert.equal(await focused(), "c-button")
    await patch(["heading", "a"])
    assert.equal(await focused(), "a-button")
    // The ghosts are copies that cannot take it.
    await settle()
    assert.equal(await focused(), "a-button")
  })

  // LiveView takes the focus from a form it sends, before the row goes.
  await t.test("a row whose form was sent gives the focus on too", async () => {
    await keeping(["heading", "a", "b"])
    await page.evaluate(async () => {
      const form = document.createElement("form")
      form.innerHTML = "<textarea></textarea>"
      window.kept.get("a").append(form)
      form.firstChild.focus()
      form.classList.add("phx-submit-loading")
      form.firstChild.blur()
      await new Promise(r => setTimeout(r, 30))
    })
    await patch(["heading", "b"])
    assert.equal(await focused(), "b-button")
  })

  await t.test("the last row of all gives the focus to what is shown outside", async () => {
    await keeping(["heading", "a"])
    await page.focus("#a-button")
    await patch([])
    assert.equal(await focused(), "outside")
  })

  await t.test("a row that left without the focus leaves it where it is", async () => {
    await keeping(["heading", "a", "b"])
    await page.focus("#outside")
    await patch(["heading", "b"])
    assert.equal(await focused(), "outside")
    await page.focus("#b-button")
    await page.focus("#outside")
    await patch(["heading"])
    assert.equal(await focused(), "outside")
  })

  await t.test("a pressed button that goes leaves the focus with its row", async () => {
    await keeping(["heading", "a", "later", "b"])
    await page.evaluate(() => {
      const now = document.createElement("button")
      now.id = "b-now"
      window.kept.get("b").append(now)
      now.focus()
      now.remove()
    })
    await patch(["heading", "b", "a", "later"])
    assert.equal(await focused(), "b-button")
  })

  await t.test("a list that does not keep the focus leaves it to others", async () => {
    await fresh(["h-active", "a:active", "b:active"])
    await page.focus("#a-button")
    await patch(["h-active", "b:active"])
    assert.equal(await focused(), "BODY")
  })

  // It also has `data-guard-taps`: the rows move under a finger that is
  // already on its way to a button. Nothing is animated here, so that a tap
  // comes well within the second on a busy machine too.
  const guarding = async specs => {
    await fresh([])
    await page.emulateMedia({reducedMotion: "reduce"})
    await page.evaluate(() => {
      const list = document.getElementById("tasks")
      list.dataset.guardTaps = ""
      const observer = new MutationObserver(() => {
        for (const el of list.querySelectorAll(":scope > div > button:not([phx-click])"))
          el.setAttribute("phx-click", "react")
      })
      observer.observe(list, {childList: true})
    })
    await page.evaluate(specs => window.load(specs), specs)
    await page.evaluate(() => new Promise(r => requestAnimationFrame(r)))
  }
  // A click where the button stands now.
  const tap = async id => {
    const box = await page.evaluate(id => {
      const {x, y, width, height} = document.getElementById(id).getBoundingClientRect()
      return {x: x + width / 2, y: y + height / 2}
    }, id)
    await page.mouse.click(box.x, box.y)
  }
  const sent = () => page.evaluate(() => window.sent)
  const said = () => page.evaluate(() => document.getElementById("copy-toast").textContent)

  await t.test("a tap on the row that took another's place is not sent, and the page says so", async () => {
    await guarding(["a", "b", "c"])
    // The row went for a reason this page had no part in.
    await patch(["b", "c"])
    await tap("b-button")
    assert.deepEqual(await sent(), [])
    assert.match(await said(), /nothing was sent/)

    // A patch that moves nothing does not begin the second again.
    await page.waitForTimeout(700)
    await patch(["b", "c"])
    await page.waitForTimeout(350)
    await tap("b-button")
    assert.deepEqual(await sent(), ["b-button"])
  })

  await t.test("a tap on any other button that sends is held back too", async () => {
    await guarding(["a", "b"])
    await page.evaluate(() => {
      const button = document.getElementById("b-button")
      button.setAttribute("phx-click", "need_action")
      button.dataset.needSend = ""
    })
    await patch(["b"])
    await tap("b-button")
    assert.deepEqual(await sent(), [])
    assert.match(await said(), /nothing was sent/)
  })

  // Review of PR #284, finding 3: the checks change under the finger.
  await t.test("a tap on a button that has become another one is held back", async () => {
    await guarding(["a", "b"])
    const becomes = (id, action, decision) => page.evaluate(([id, action, decision]) => {
      const button = document.querySelector("#b-button, #b-fix, #b-merge")
      button.id = id
      button.setAttribute("phx-click", "need_action")
      button.setAttribute("phx-value-do", action)
      button.setAttribute("phx-value-decision", decision)
      button.dataset.needSend = ""
    }, [id, action, decision])
    await becomes("b-fix", "fix", "b@1;1;failed")
    await patch(["a", "b"])
    await page.waitForTimeout(1_050)
    await becomes("b-merge", "merge", "b@1;1;passed")
    await patch(["a", "b"])
    await tap("b-merge")
    assert.deepEqual(await sent(), [])
    assert.match(await said(), /nothing was sent/)

    // The same button, about another commit.
    await page.waitForTimeout(1_050)
    await becomes("b-merge", "merge", "b@2;1;passed")
    await patch(["a", "b"])
    await tap("b-merge")
    assert.deepEqual(await sent(), [])
    await page.waitForTimeout(1_050)
    await tap("b-merge")
    assert.deepEqual(await sent(), ["b-merge"])
  })

  await t.test("the second begins when the row goes, however long after the answer", async () => {
    await guarding(["a", "b"])
    await tap("a-button")
    assert.deepEqual(await sent(), ["a-button"])
    await page.waitForTimeout(1_100)
    await patch(["b"])
    await tap("b-button")
    assert.deepEqual(await sent(), ["a-button"])
  })

  await t.test("a row that comes moves the others too", async () => {
    await guarding(["a", "b"])
    await patch(["new", "a", "b"])
    await tap("a-button")
    assert.deepEqual(await sent(), [])
  })

  await t.test("an answer by keyboard is sent at once", async () => {
    await guarding(["a", "b"])
    await patch(["b"])
    await page.focus("#b-button")
    await page.keyboard.press("Space")
    await page.keyboard.press("Enter")
    assert.deepEqual(await sent(), ["b-button", "b-button"])
    assert.equal(await said(), "")
  })

  await t.test("rows that move because the reader folded a group hold nothing back", async () => {
    await guarding(["a"])
    await page.evaluate(() => {
      const heading = document.createElement("h3")
      heading.id = "heading"
      heading.innerHTML = '<button id="fold" aria-expanded="false">Fold</button>'
      document.getElementById("tasks").prepend(heading)
      window.hook.updated()
    })
    await page.waitForTimeout(1_050)
    await page.evaluate(() => document.getElementById("fold").setAttribute("aria-expanded", "true"))
    await patch(["a", "b"])
    await tap("b-button")
    assert.deepEqual(await sent(), ["b-button"])
  })
})
