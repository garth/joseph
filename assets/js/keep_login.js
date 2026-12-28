// Has an open page's session cookie renewed. A browser drops the cookie a
// fixed time after it was last set, and a tab that stays connected asks for
// no page, so a tab in daily use would one day find its login gone. The
// server gives the cookie again only when it is getting old
// (JosephWeb.Auth.renew_cookie/2).

const ADDRESS = "/login/renew"
const HOUR = 60 * 60 * 1000
const DAY = 24 * HOUR

// The timer is short and the clock is looked at, because a timer stands
// still while the machine sleeps.
export function keepLogin({
  now = () => Date.now(),
  get = (...args) => fetch(...args),
  repeat = (run, ms) => setInterval(run, ms),
  token = document.querySelector("meta[name='csrf-token']").getAttribute("content"),
} = {}) {
  let last = now()
  repeat(async () => {
    if (now() - last < DAY) return
    const before = last
    last = now()
    try {
      // A device that is logged out is sent to the login page, which the
      // page itself hears of over its connection.
      await get(ADDRESS, {method: "POST", headers: {"x-csrf-token": token}, redirect: "manual"})
    } catch {
      last = before
    }
  }, HOUR)
}
