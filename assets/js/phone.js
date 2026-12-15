// The settings page's part in the Android app's own connection to the
// server, which a service in the app keeps open while the app is closed
// (Joseph.Phone on the server, ConnectionService in android/). The hook
// is on the "This phone" section, which the server draws only once the
// app has answered, so a browser never sees it.
//
// The app proves who it is with a key pair it makes in the Android
// Keystore. This page is logged in already, so it is the one that hands
// the public half to the server:
//
//   page -> app   {type: "connection-state"}   asked when the section is drawn
//   app -> page   {type: "connection", enrolled, device, state, notifications, location}
//                                               whether the app holds a key, the
//                                               device the server says the key
//                                               is for (null until the app has
//                                               connected once), how
//                                               its connection stands, and
//                                               whether Android lets it show
//                                               notifications; sent again when
//                                               any of it changes
//   page -> app   {type: "connect"}             the user pressed Connect
//   app -> page   {type: "app-key", public_key, app}
//                                               a new key's public half, in
//                                               Base64, and the app's version;
//                                               or {type: "connection-failed"}
//   page -> app   {type: "enrolled", public_key}
//                                               the server has this key: the app
//                                               connects, if it is the key it
//                                               made last and it was waiting to
//                                               hear
//   page -> app   {type: "disconnect"}          the user pressed Disconnect: the
//                                               app asks them itself, and only
//                                               then stops and forgets its key
//   app -> page   {type: "disconnected"}        it has, and the server can
//                                               forget the key too
//   page -> app   {type: "location-on"}         the user wants Joseph to be able
//                                               to ask where the phone is: the
//                                               app asks them itself, then
//                                               Android, and answers with a
//                                               "connection" message
//   page -> app   {type: "location-off"}        and no longer
//   page -> app   {type: "notifications-ask"}   the user turned notifications
//                                               on: the app asks Android to let
//                                               it show them, if it does not
//                                               already, and answers with a
//                                               "connection" message
//
// The app does not take a page's word alone for anything that costs the
// user their connection: it asks before it disconnects or replaces a key,
// and it starts with a key only when it was waiting to hear about that
// key. Any page of the server's origin can send these messages.

import {hasApp, onApp, tellApp} from "./android.js"

// What the server is told of the app's answer: "on" while the app holds
// a key, with the device the key was enrolled for, and "off" otherwise.
export const appState = message => {
  const enrolled = message.enrolled === true
  return {
    state: enrolled ? "on" : "off",
    device: enrolled && typeof message.device === "string" ? message.device : null,
    // Whether Android lets the app show notifications, when the app says.
    notifications: typeof message.notifications === "boolean" ? message.notifications : null,
    // Whether the user has let Joseph ask where the phone is: "on", "off",
    // or what Android puts in the way ("permission", "background").
    location: typeof message.location === "string" ? message.location : null,
  }
}

// What the server is given to enrol, or null when the app's answer is
// not a key.
export const enrolment = message => {
  if (typeof message.public_key !== "string" || message.public_key === "") return null
  return {public_key: message.public_key, app: typeof message.app === "string" ? message.app : null}
}

export const Phone = {
  mounted() {
    if (!hasApp()) return

    // The events go to whichever view or component drew the section.
    const tell = (event, payload) => this.pushEventTo(this.el, event, payload)

    this.stop = [
      onApp("connection", message => tell("phone_state", appState(message))),
      onApp("app-key", message => {
        const key = enrolment(message)
        tell(key ? "phone_enrol" : "phone_state", key || {state: "failed"})
      }),
      onApp("connection-failed", () => tell("phone_state", {state: "failed"})),
      onApp("disconnected", () => tell("phone_forget", {})),
    ]

    this.handleEvent("phone:connect", () => tellApp({type: "connect"}))
    this.handleEvent("phone:enrolled", ({public_key}) => tellApp({type: "enrolled", public_key}))
    this.handleEvent("phone:disconnect", () => tellApp({type: "disconnect"}))
    this.handleEvent("phone:ask-notifications", () => tellApp({type: "notifications-ask"}))
    this.handleEvent("phone:location", ({on}) => tellApp({type: on ? "location-on" : "location-off"}))

    tellApp({type: "connection-state"})
  },

  destroyed() {
    for (const stop of this.stop || []) stop()
  },
}
