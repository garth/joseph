// The timings of the motion in app.css (--motion-*, which the "Working"
// line and the room the list keeps for it use) are those of the messages
// growing in and shrinking away (assets/js/list_motion.js), so that the
// two feel the same. Run with `node --test assets/test/`.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import {ENTER_EASING, ENTER_MS, LEAVE_EASING, LEAVE_MS} from "../js/list_motion.js"

const css = readFileSync(new URL("../css/app.css", import.meta.url), "utf8")

const token = name => {
  const found = css.match(new RegExp(`--motion-${name}:\\s*([^;]+);`))
  assert.ok(found, `app.css sets --motion-${name}`)
  return found[1].trim()
}

test("app.css moves with the messages' timings and easings", () => {
  assert.equal(token("enter"), `${ENTER_MS}ms`)
  assert.equal(token("leave"), `${LEAVE_MS}ms`)
  assert.equal(token("enter-ease"), ENTER_EASING)
  assert.equal(token("leave-ease"), LEAVE_EASING)
})
