// Tests for assets/js/schedule_link.js.
import {test} from "node:test"
import assert from "node:assert/strict"

import {scheduleLink} from "../js/schedule_link.js"

test("turns the old page's fragment into the overlay's parameter", () => {
  assert.equal(
    scheduleLink("https://joseph.example/?schedules=1#schedule-weekly-report"),
    "https://joseph.example/?schedules=1&schedule=weekly-report",
  )
})

test("leaves every other address alone", () => {
  for (const href of [
    "https://joseph.example/",
    "https://joseph.example/?schedules=1",
    "https://joseph.example/#schedule-weekly",
    "https://joseph.example/?schedules=1#schedule-",
    "https://joseph.example/?schedules=1#schedule-Bad%20id",
    "https://joseph.example/?schedules=1#other",
  ]) {
    assert.equal(scheduleLink(href), null, href)
  }
})
