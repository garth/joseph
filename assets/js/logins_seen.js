// Says when the notice of other devices' logins has been on screen.
//
// The server sends the ids of the logins a page shows ("logins_shown",
// from JosephWeb.Auth) and counts them as seen only when they come back
// ("logins_seen"). They go back once the page is visible, at once or
// when it next comes on screen, so a page in the background leaves them
// for the next page to show. `hook` is the Visibility hook, `doc` the
// document. The returned function is to be called when the page's
// visibility changes.
export function loginsSeen(hook, doc = document) {
  let shown = null

  const check = () => {
    if (!shown || doc.visibilityState !== "visible") return
    hook.pushEvent("logins_seen", {ids: shown})
    shown = null
  }

  hook.handleEvent("logins_shown", ({ids}) => {
    shown = ids
    check()
  })

  return check
}
