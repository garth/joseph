// Clears this device's own notifications once a page shows what they
// were about. The server cannot do it: Web Push has no message that
// removes a notification without showing another (a browser insists that
// every push shows one), so a notification on a device nobody opens stays
// until it is dismissed. The Android app's are cleared by the server,
// over the app's own connection (Joseph.Push.withdraw/1).
//
// Tags are the server's (Joseph.Push.Notifier): "message-<session>-<seq>"
// for something Joseph said, "catch-up" for the summary of several, and
// "permission-<session>-<seq>" for a request for a decision.

// Whether the page at `path` shows what the notification tagged `tag` is
// about. The front page has the conversation and every open request. A
// session's page has that session's requests.
export const clears = (tag, path) => {
  if (typeof tag !== "string" || typeof path !== "string") return false
  if (path === "/") return tag === "catch-up" || tag.startsWith("message-") || tag.startsWith("permission-")
  const session = /^\/sessions\/([^/]+)\/?$/.exec(path)
  return session != null && tag.startsWith(`permission-${session[1]}-`)
}

// Closes the notifications the page on screen makes pointless. Called
// when a page loads, is navigated to, or comes back on screen.
export async function clearShown(path = window.location.pathname) {
  try {
    if (document.visibilityState !== "visible" || !("serviceWorker" in navigator)) return
    const registration = await navigator.serviceWorker.getRegistration()
    if (!registration || !registration.getNotifications) return
    for (const notification of await registration.getNotifications()) {
      if (clears(notification.tag, path)) notification.close()
    }
  } catch (_error) {
    // A browser that will not list them keeps them.
  }
}
