// The QR decoder for browsers whose own BarcodeDetector is missing or
// reads no QR codes (Safari, Firefox, Chrome on Linux and Windows). It is
// a bundle of its own beside app.js, which login_scan.js adds to the login
// page only when the scanner opens there, so no other page fetches it.
//
// A script added like that exports nothing, so it leaves its one function
// on the window for login_scan.js.
//
// The decoder is qr by Paul Miller, 0.7.2, MIT (assets/vendor/qr, which
// holds the package's index.js and decode.js unchanged). To update it,
// replace those two files and LICENSE with the new package's.
import {decodeQR} from "../vendor/qr/decode.js"

// How long one picture may take, in milliseconds, before the decoder gives
// it up and the next one gets its turn.
const TIME_LIMIT = 150

// The text of the QR code in `image` (an ImageData), or null when there is
// none that can be read.
export function readQR(image) {
  try {
    return decodeQR(image, {timeLimit: TIME_LIMIT})
  } catch (_error) {
    return null
  }
}

globalThis.JosephQR = {readQR}
