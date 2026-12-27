import {test} from "node:test"
import assert from "node:assert/strict"
import {requestToken, MOST_ASKS} from "../js/token_request.js"

// Timers that run only when told to.
const clock = () => {
  let now = 0
  let next = 1
  const pending = new Map()
  return {
    setTimeout(fn, ms) {
      const id = next++
      pending.set(id, {fn, at: now + ms})
      return id
    },
    clearTimeout(id) {
      pending.delete(id)
    },
    advance(ms) {
      now += ms
      for (const [id, {fn, at}] of [...pending]) {
        if (at <= now) {
          pending.delete(id)
          fn()
        }
      }
    },
  }
}

const outcome = promise =>
  promise.then(
    token => ({token}),
    error => ({error: error.message}),
  )

test("the server's token comes back", async () => {
  const timers = clock()
  const request = requestToken(reply => reply({token: "t1"}), {timeoutMs: 5000, timers})
  assert.deepEqual(await outcome(request.promise), {token: "t1"})
})

test("an ask lost with the old connection is asked again on the new one", async () => {
  // What the Pixel did after sleeping: the first ask went over a dead
  // socket and was never answered.
  const timers = clock()
  const replies = []
  const request = requestToken(reply => replies.push(reply), {timeoutMs: 5000, timers})
  timers.advance(300)
  request.again()
  assert.equal(replies.length, 2)
  replies[1]({token: "fresh"})
  assert.deepEqual(await outcome(request.promise), {token: "fresh"})
})

test("asking again gives the new connection the whole wait", async () => {
  const timers = clock()
  const replies = []
  const request = requestToken(reply => replies.push(reply), {timeoutMs: 5000, timers})
  timers.advance(4900)
  request.again()
  timers.advance(4900)
  replies[1]({token: "late"})
  assert.deepEqual(await outcome(request.promise), {token: "late"})
})

test("no answer within the wait is a lost connection", async () => {
  const timers = clock()
  const request = requestToken(() => {}, {timeoutMs: 5000, timers})
  timers.advance(5000)
  assert.deepEqual(await outcome(request.promise), {error: "connection"})
})

test("the server's refusal is passed on", async () => {
  const timers = clock()
  const request = requestToken(reply => reply({error: "disabled"}), {timeoutMs: 5000, timers})
  assert.deepEqual(await outcome(request.promise), {error: "disabled"})
  const blank = requestToken(reply => reply(undefined), {timeoutMs: 5000, timers})
  assert.deepEqual(await outcome(blank.promise), {error: "unauthorised"})
})

test("the first answer counts, from whichever ask", async () => {
  const timers = clock()
  const replies = []
  const request = requestToken(reply => replies.push(reply), {timeoutMs: 5000, timers})
  request.again()
  replies[0]({token: "first"})
  replies[1]({token: "second"})
  assert.deepEqual(await outcome(request.promise), {token: "first"})
})

test("a connection that keeps dropping is not asked for ever", () => {
  const timers = clock()
  let asks = 0
  const request = requestToken(() => asks++, {timeoutMs: 5000, timers})
  for (let i = 0; i < 10; i++) request.again()
  assert.equal(asks, MOST_ASKS)
})

test("nothing is asked or decided once it is dropped or answered", async () => {
  const timers = clock()
  let asks = 0
  const request = requestToken(reply => {
    asks++
    reply({token: "t"})
  }, {timeoutMs: 5000, timers})
  await request.promise
  request.again()
  assert.equal(asks, 1)

  const dropped = requestToken(() => asks++, {timeoutMs: 5000, timers})
  dropped.drop()
  dropped.again()
  timers.advance(10_000)
  assert.equal(asks, 2)
})
