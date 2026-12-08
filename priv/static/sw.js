// Joseph's service worker. It shows the notifications the server pushes
// and opens the right page when one is pressed. It caches nothing: every
// page needs the live server.

self.addEventListener("install", () => self.skipWaiting())
self.addEventListener("activate", event => event.waitUntil(self.clients.claim()))

self.addEventListener("push", event => {
  let data = {}
  try {
    data = event.data ? event.data.json() : {}
  } catch (_error) {
    data = {title: "Joseph", body: event.data ? event.data.text() : ""}
  }

  event.waitUntil(
    self.registration.showNotification(data.title || "Joseph", {
      body: data.body || "",
      tag: data.tag,
      icon: "/icons/icon-192.png",
      badge: "/icons/badge.png",
      data: {url: data.url || "/"},
    })
  )
})

// Goes to a window that is already open if there is one.
self.addEventListener("notificationclick", event => {
  event.notification.close()
  const url = new URL(event.notification.data.url || "/", self.location.origin).href

  event.waitUntil(
    self.clients.matchAll({type: "window", includeUncontrolled: true}).then(async windows => {
      for (const client of windows) {
        if ("focus" in client) {
          await client.focus()
          if ("navigate" in client && client.url !== url) await client.navigate(url)
          return
        }
      }
      await self.clients.openWindow(url)
    })
  )
})
