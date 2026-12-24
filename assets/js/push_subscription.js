// This browser's push subscription, taken afresh. notifications.js is not
// importable by the node tests, so what they check is here.

export function keyBytes(base64url) {
  const base64 = base64url.replace(/-/g, "+").replace(/_/g, "/")
  const text = atob(base64 + "=".repeat((4 - (base64.length % 4)) % 4))
  return Uint8Array.from(text, character => character.charCodeAt(0))
}

// Subscribes under the server's key. A subscription the browser holds
// already is dropped first: `subscribe` would hand the same one back, or
// fail when it was made under another key, and the server may have
// refused that one.
export async function subscribeAfresh(pushManager, key) {
  const held = await pushManager.getSubscription()
  if (held) await held.unsubscribe()
  return pushManager.subscribe({userVisibleOnly: true, applicationServerKey: keyBytes(key)})
}
