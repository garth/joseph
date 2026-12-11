// The one socket a page opens to JosephWeb.UserSocket, for what LiveView
// does not carry: the terminal and dictation. Opened when first needed.

import {Socket} from "phoenix"

let socket = null

export function userSocket() {
  if (!socket) {
    socket = new Socket("/socket")
    socket.connect()
  }
  return socket
}
