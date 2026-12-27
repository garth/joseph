// Asks the server for a dictation's token over the page's LiveView, and
// asks again on the new connection when the LiveView comes back.
//
// On a phone that has slept, the LiveView's socket is dead but the page
// does not know it yet. A dictation started then (the assistant gesture's
// first one, on the Pixel) sent its ask over the dead socket. LiveView
// reconnected about 0.3 s later, and the ask, sent on a channel that no
// longer existed, was never answered, so the dictation failed after
// TOKEN_MS with "The connection to the server was lost". LiveView answers
// nothing for such a push either, so the Dictation hook calls again() from
// its reconnected() callback.
//
// The token is the same as before: the server's answer to the same
// event, with the same checks. Only the asking is repeated.
//
// `ask(reply)` sends the request, and calls reply with the server's
// answer if one comes. The promise resolves with the first token, or
// rejects with "connection" when no answer comes within `timeoutMs` of the
// last ask, or with the server's reason. It is pure (the timers are given),
// and assets/test/token_request.test.mjs tests it in node.

// The most asks for one token: a connection that keeps dropping fails the
// dictation, as one that never answers does.
export const MOST_ASKS = 3

export function requestToken(ask, {timeoutMs, timers = globalThis}) {
  let asks = 0
  let over = false
  let timer = null
  let settle = null

  const promise = new Promise((resolve, reject) => {
    settle = (error, token) => {
      if (over) return
      over = true
      timers.clearTimeout(timer)
      if (error) reject(error)
      else resolve(token)
    }
  })

  const send = () => {
    if (over) return
    asks += 1
    timers.clearTimeout(timer)
    timer = timers.setTimeout(() => settle(new Error("connection")), timeoutMs)
    // An answer to an earlier ask is as good as one to the last.
    ask(reply => {
      if (reply && reply.token) settle(null, reply.token)
      else settle(new Error((reply && reply.error) || "unauthorised"))
    })
  }

  send()
  return {
    promise,
    // The LiveView is connected again: the ask before may be lost.
    again() {
      if (!over && asks < MOST_ASKS) send()
    },
    // Nothing is waiting for it any more.
    drop() {
      over = true
      timers.clearTimeout(timer)
    },
  }
}
