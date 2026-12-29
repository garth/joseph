// Written by the Joseph server beside `index.js` for one session (see
// Joseph.Harness.OpenCode). OpenCode's terminal UI loads this half of the
// plugin. The other half makes a new session and sends it its first message,
// and the UI, which began on its home page because the session did not exist
// yet, opens the session once that message is on its way (`first`, the file
// it was in, is gone), so that nothing typed here comes before it.
import { existsSync } from "node:fs"

const sessionID = __SESSION__
const first = __FIRST__

export default {
  id: "joseph.screen",
  setup(ctx) {
    const timer = setInterval(async () => {
      if (ctx.ui.router.current().type !== "home") return clearInterval(timer)
      if (existsSync(first)) return
      const session = await ctx.client.session.get({ sessionID }).catch(() => null)
      if (session) ctx.ui.router.navigate({ type: "session", sessionID })
    }, 250)

    return () => clearInterval(timer)
  },
}
