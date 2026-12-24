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

// The text of the QR code in `image` (an ImageData), or null when there is
// none that can be read. The decoder looks at a picture once (`effort`), as
// the camera's next one is the better second try. Its `timeLimit` counts
// only between tries and would not stop the first, so login_scan.js limits
// the time by the size of the picture (PIXELS).
export function readQR(image) {
  try {
    return decodeQR(image, {effort: 1})
  } catch (_error) {
    return null
  }
}

globalThis.JosephQR = {readQR}
