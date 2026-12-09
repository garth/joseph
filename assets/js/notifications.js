// Notifications on this device. The service worker is registered on every
// page, which is also what lets a browser offer to install Joseph as an
// app. The hook is the switch on the settings page.

import {inApp} from "./android"

export function registerServiceWorker() {
  if (!("serviceWorker" in navigator)) return Promise.resolve(null)
  return navigator.serviceWorker.register("/sw.js").catch(() => null)
}

function keyBytes(base64url) {
  const base64 = base64url.replace(/-/g, "+").replace(/_/g, "/")
  const text = atob(base64 + "=".repeat((4 - (base64.length % 4)) % 4))
  return Uint8Array.from(text, character => character.charCodeAt(0))
}

// Why notifications cannot be turned on here, or null when they can.
function obstacle() {
  // The Android app's WebView has no Web Push, and the app does not have
  // notifications of its own yet.
  if (inApp()) return "app"
  if (!window.isSecureContext) return "insecure"
  if (!("serviceWorker" in navigator) || !("PushManager" in window) || !("Notification" in window)) {
    // An iPhone or iPad offers push only to an app on the home screen.
    const apple = /iPhone|iPad|iPod/.test(navigator.userAgent)
    return apple && !navigator.standalone ? "install" : "unsupported"
  }
  if (Notification.permission === "denied") return "denied"
  return null
}

export const Notifications = {
  mounted() {
    this.handleEvent("push:enable", ({key}) => this.enable(key))
    this.handleEvent("push:disable", () => this.disable())
    this.report()
  },

  // Tells the page what this browser can do and whether it is subscribed.
  async report() {
    const problem = obstacle()
    if (problem) return this.pushEvent("push_state", {state: problem})

    const registration = await registerServiceWorker()
    const subscription = registration && (await registration.pushManager.getSubscription())
    this.pushEvent("push_state", {state: subscription ? "on" : "off"})
  },

  async enable(key) {
    try {
      const permission = await Notification.requestPermission()
      if (permission !== "granted") return this.pushEvent("push_state", {state: permission === "denied" ? "denied" : "off"})

      const registration = await registerServiceWorker()
      await navigator.serviceWorker.ready
      const subscription = await registration.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: keyBytes(key),
      })
      this.pushEvent("push_subscribed", subscription.toJSON())
    } catch (error) {
      this.pushEvent("push_state", {state: "failed", reason: String(error)})
    }
  },

  async disable() {
    const registration = await registerServiceWorker()
    const subscription = registration && (await registration.pushManager.getSubscription())
    if (subscription) await subscription.unsubscribe()
    this.pushEvent("push_unsubscribed", {})
  },
}
