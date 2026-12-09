// Keeps a page that fills the screen (.app-fill) above the on-screen
// keyboard.
//
// Safari on an iPhone does not make the page shorter when the keyboard
// opens. It draws the keyboard over the page and scrolls the whole page up
// to show the field, which takes the header off the screen. The visual
// viewport is what is left above the keyboard, so while it is much shorter
// than the window its height is given to the page as --viewport-height
// (see app.css) and the page is put back at the top.
//
// A pinch zoom also makes the visual viewport smaller, and the page must
// not follow that.
const KEYBOARD_MIN = 120

export function watchViewport() {
  const viewport = window.visualViewport
  if (!viewport) return

  const root = document.documentElement
  let covered = false

  const update = () => {
    const fills = document.querySelector(".app-fill") !== null
    const zoomed = Math.abs(viewport.scale - 1) > 0.01
    const now = fills && !zoomed && window.innerHeight - viewport.height > KEYBOARD_MIN

    if (now) {
      root.style.setProperty("--viewport-height", `${Math.round(viewport.height)}px`)
      if (window.scrollY !== 0 || viewport.offsetTop !== 0) window.scrollTo(0, 0)
    } else if (covered && !zoomed) {
      root.style.removeProperty("--viewport-height")
    }

    if (!zoomed) covered = now
  }

  viewport.addEventListener("resize", update)
  viewport.addEventListener("scroll", update)
  window.addEventListener("phx:page-loading-stop", update)
}
