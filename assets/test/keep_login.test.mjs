import {test} from "node:test"
import assert from "node:assert/strict"
import {keepLogin} from "../js/keep_login.js"

const HOUR = 60 * 60 * 1000

function page({fails = () => false} = {}) {
  let time = 0
  let tick
  const asked = []
  keepLogin({
    now: () => time,
    get: async address => {
      asked.push([address, time / HOUR])
      if (fails()) throw new TypeError("no network")
    },
    repeat: (run, ms) => {
      assert.equal(ms, HOUR)
      tick = run
    },
  })
  return {asked, pass: async hours => { time += hours * HOUR; await tick() }}
}

test("a page that stays open has its cookie renewed once a day", async () => {
  const {asked, pass} = page()
  for (let hour = 0; hour < 50; hour++) await pass(1)
  assert.deepEqual(asked, [["/login/renew", 24], ["/login/renew", 48]])
})

test("a machine that slept through the day asks when it wakes", async () => {
  const {asked, pass} = page()
  await pass(1)
  await pass(70)
  assert.equal(asked.length, 1)
})

test("one that could not ask tries again within the hour", async () => {
  let down = true
  const {asked, pass} = page({fails: () => down})
  await pass(24)
  down = false
  await pass(1)
  await pass(1)
  assert.deepEqual(asked.map(([, hour]) => hour), [24, 25])
})
