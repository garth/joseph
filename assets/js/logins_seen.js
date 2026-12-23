// Says when the notice of other devices' logins has been on screen.
//
// The server sends the ids of the logins a page shows ("logins_shown",
// from JosephWeb.Auth) and counts them as seen only when they come back
// ("logins_seen"). They go back once the page is visible, at once or
// when it next comes on screen, so a page in the background leaves them
// for the next page to show. With the ids comes the notice's text, and
// they go back only while that text is still what #flash-info says: a
// notice that another message replaced, or that was closed, while the
// page was in the background was never on screen. `hook` is the
// Visibility hook, `doc` the document. The returned function is to be
// called when the page's visibility changes.
export function loginsSeen(hook, doc = document) {
  let shown = null

  const check = () => {
    if (!shown || doc.visibilityState !== "visible") return
    const {ids, notice} = shown
    shown = null
    const flash = doc.getElementById("flash-info")
    if (notice && flash?.textContent.includes(notice)) hook.pushEvent("logins_seen", {ids})
  }

  hook.handleEvent("logins_shown", ({ids, notice}) => {
    shown = {ids, notice}
    check()
  })

  return check
}
