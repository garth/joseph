// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {planMotion, frames} from "../js/task_motion.js"

const item = (id, group = null) => ({id, group})

test("nothing moves when the list is the same", () => {
  const list = [item("tasks-group-active"), item("task-a", "active"), item("task-b", "active")]
  assert.deepEqual(planMotion(list, list), {enter: [], leave: []})
})

test("a new task grows in and nothing leaves", () => {
  const before = [item("tasks-group-active"), item("task-a", "active")]
  const after = [item("tasks-group-active"), item("task-new", "active"), item("task-a", "active")]
  assert.deepEqual(planMotion(before, after), {enter: ["task-new"], leave: []})
})

test("a task that leaves shrinks away before the item that followed it", () => {
  const before = [item("tasks-group-finished"), item("task-a", "finished"), item("task-b", "finished")]
  const after = [item("tasks-group-finished"), item("task-b", "finished")]
  assert.deepEqual(planMotion(before, after), {
    enter: [],
    leave: [{id: "task-a", before: "task-b", after: null}],
  })
})

test("the last item leaves after the one before it", () => {
  const before = [item("tasks-group-finished"), item("task-a", "finished")]
  const after = [item("tasks-group-finished")]
  assert.deepEqual(planMotion(before, after).leave, [
    {id: "task-a", before: null, after: "tasks-group-finished"},
  ])
})

test("a list emptied leaves its items at the end", () => {
  const before = [item("tasks-group-active"), item("task-a", "active")]
  assert.deepEqual(planMotion(before, []).leave, [
    {id: "tasks-group-active", before: null, after: null},
    {id: "task-a", before: null, after: null},
  ])
})

test("a task moving from Active to Finished leaves its old place and enters the new one", () => {
  const before = [
    item("tasks-group-active"),
    item("task-a", "active"),
    item("tasks-group-finished"),
    item("task-b", "finished"),
  ]
  const after = [item("tasks-group-finished"), item("task-a", "finished"), item("task-b", "finished")]

  const {enter, leave} = planMotion(before, after)
  assert.deepEqual(enter, ["task-a"])
  // The Active heading goes with its last task. Both stand before the
  // Finished heading, which stays where it was.
  assert.deepEqual(leave, [
    {id: "tasks-group-active", before: "tasks-group-finished", after: null},
    {id: "task-a", before: "tasks-group-finished", after: null},
  ])
})

test("a group heading that appears grows in", () => {
  const before = [item("tasks-group-finished"), item("task-b", "finished")]
  const after = [
    item("tasks-group-active"),
    item("task-a", "active"),
    item("tasks-group-finished"),
    item("task-b", "finished"),
  ]
  assert.deepEqual(planMotion(before, after).enter, ["tasks-group-active", "task-a"])
})

test("a re-sort within a group moves nothing", () => {
  const before = [item("tasks-group-paused"), item("task-a", "paused"), item("task-b", "paused")]
  const after = [item("tasks-group-paused"), item("task-b", "paused"), item("task-a", "paused")]
  assert.deepEqual(planMotion(before, after), {enter: [], leave: []})
})

test("an item with no group never counts as moved", () => {
  const before = [item("task-a", "active")]
  const after = [item("task-a")]
  assert.deepEqual(planMotion(before, after), {enter: [], leave: []})
})

test("the frames take back the item's room and its margin", () => {
  const {enter, leave} = frames(72, 8)
  assert.deepEqual(enter[0], {marginBottom: "-72px", clipPath: "inset(0 0 100% 0)", opacity: 0})
  assert.deepEqual(enter[1], {marginBottom: "8px", clipPath: "inset(0 0 0 0)", opacity: 1})
  assert.deepEqual(leave, [enter[1], enter[0]])
})

test("an item at the end takes back the gap above it too", () => {
  const {enter, leave} = frames(72, 0, 8)
  assert.deepEqual(enter[0], {marginBottom: "-80px", clipPath: "inset(0 0 100% 0)", opacity: 0})
  assert.deepEqual(enter[1], {marginBottom: "0px", clipPath: "inset(0 0 0 0)", opacity: 1})
  assert.deepEqual(leave, [enter[1], enter[0]])
})
