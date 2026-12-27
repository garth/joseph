// Keeps the page from noticing that the Android app shows it for a moment.
//
// Chromium freezes a page that has been hidden for a minute, and the page
// has to go on while a reply is read, or waited for, with the screen off.
// So the app tells the web view, now and then, that the page is visible
// and hidden again (PageAwake.kt). Nobody is looking at it, so nothing
// here may take that for the user coming back: the server would hold back
// notifications, and a notice of another device's login would count as
// seen.
//
//   app -> page   {type: "stir"}        the page is about to be shown for a
//                                       moment
//
// The changes of visibility are kept from the page until STIR_MS have
// passed. If the user did come back meanwhile, the page hears of it then.

export const STIR_MS = 1_000

export function ignoreStirs(listen, win = window) {
  let timer = null
  // On the window, and capturing, it comes before every listener on the document.
  win.addEventListener("visibilitychange", event => {
    if (timer !== null) event.stopImmediatePropagation()
  }, true)
  return listen("stir", () => {
    win.clearTimeout(timer)
    timer = win.setTimeout(() => {
      timer = null
      if (win.document.visibilityState === "visible") win.document.dispatchEvent(new win.Event("visibilitychange", {bubbles: true}))
    }, STIR_MS)
  })
}
