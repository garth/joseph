// The script half of glass.css: refraction, in Chromium only.
//
// An element with the class glass-refract and the GlassRefract hook gets
// an SVG filter of its own whose displacement map is drawn for its size
// and corner radius, so the backdrop bends at the rounded edge as through
// a lens and is left alone in the middle. The idea of an
// feDisplacementMap used through `backdrop-filter: url(#…)`, and of
// checking the engine and not trusting @supports, comes from
// creativoma/liquid-glass and Liqvued (both MIT) and @sofyan/glass (MIT);
// this code is new.
//
// The filter is named in the element's own --glass-lens, which glass.css
// puts in its backdrop-filter. LiveView takes away what it did not render
// when it next draws an element, so the hook has it leave the element's
// style alone (`ignoreAttributes`). The property is not on <html>: a
// custom property is inherited, and one written there made the browser
// work out the style of the whole page again.
//
// Each lens is one more pass over the backdrop for the browser, so keep
// it to one or two large surfaces. The header is the only one.

// CSS.supports("backdrop-filter", "url(#x)") cannot be trusted: Safari,
// and every browser on iOS, which are all WebKit, answers yes and then
// draws no backdrop at all, and Firefox 157 answered yes as well. Only
// Chromium was seen to draw the lens. So: ask for Chromium by name.
// userAgentData exists only in Chromium; the user-agent string is the
// fallback, with the iOS browsers, which say "Chrome" but are WebKit,
// ruled out.
export const isChromium = (nav = navigator) => {
  const brands = nav.userAgentData && nav.userAgentData.brands
  if (brands && brands.some(b => /Chromium|Google Chrome|Microsoft Edge/.test(b.brand))) {
    return true
  }
  const ua = nav.userAgent || ""
  return /\b(Chrome|Chromium|Edg)\//.test(ua) && !/\b(CriOS|FxiOS|EdgiOS)\b/.test(ua)
}

const wantsRefraction = () => {
  if (!isChromium()) return false
  if (!window.CSS || !CSS.supports("backdrop-filter", "blur(1px)")) return false
  if (matchMedia("(prefers-reduced-transparency: reduce)").matches) return false
  if (matchMedia("(prefers-contrast: more)").matches) return false
  if (navigator.connection && navigator.connection.saveData) return false
  return true
}

// One value of the displacement map: how far the pixel at (x, y) of a
// rounded rectangle w by h is pushed along the outward normal, as
// [across, down] between -1 and 1. Inside a band along the edge (the
// bezel) the push is stronger the nearer the edge, so the backdrop there
// is pulled in from further out, the way a thick curved rim bends light.
// In the middle it is nothing.
export const displacement = (x, y, w, h, radius, bezel) => {
  const r = Math.min(radius, w / 2, h / 2)
  // Signed distance to the rounded rectangle, and its normal.
  const px = x + 0.5 - w / 2
  const py = y + 0.5 - h / 2
  const qx = Math.abs(px) - (w / 2 - r)
  const qy = Math.abs(py) - (h / 2 - r)
  let nx, ny, dist
  if (qx > 0 && qy > 0) {
    const len = Math.hypot(qx, qy) || 1
    dist = r - len
    nx = qx / len
    ny = qy / len
  } else if (qx > qy) {
    dist = r - qx
    nx = 1
    ny = 0
  } else {
    dist = r - qy
    nx = 0
    ny = 1
  }
  nx *= Math.sign(px) || 1
  ny *= Math.sign(py) || 1

  // 1 at the edge, 0 at the inner side of the bezel, eased.
  let t = 1 - Math.min(Math.max(dist / bezel, 0), 1)
  t = t * t * (3 - 2 * t)
  return [nx * t, ny * t]
}

// The map as an image the size of the element. Red moves pixels across
// and green up and down; 128 is "stay".
function drawMap(w, h, radius, bezel) {
  const canvas = document.createElement("canvas")
  canvas.width = w
  canvas.height = h
  const ctx = canvas.getContext("2d")
  const img = ctx.createImageData(w, h)
  const d = img.data
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const [dx, dy] = displacement(x, y, w, h, radius, bezel)
      const i = (y * w + x) * 4
      d[i] = 128 + dx * 127
      d[i + 1] = 128 + dy * 127
      d[i + 2] = 128
      d[i + 3] = 255
    }
  }
  ctx.putImageData(img, 0, 0)
  return canvas.toDataURL()
}

const SVG = "http://www.w3.org/2000/svg"
let defs = null
function ensureDefs() {
  if (defs && defs.isConnected) return defs
  const svg = document.createElementNS(SVG, "svg")
  svg.setAttribute("aria-hidden", "true")
  svg.setAttribute("width", "0")
  svg.setAttribute("height", "0")
  svg.style.position = "absolute"
  defs = document.createElementNS(SVG, "defs")
  svg.appendChild(defs)
  // Beside <body>'s other children, outside anything LiveView draws.
  document.body.appendChild(svg)
  return defs
}

let next = 0
// Which hook last gave each element its lens: on the way from one page to
// the next, LiveView may keep the header's element for the new page, whose
// hook is there before the old one is told it has gone, and the old one
// must then leave the lens alone.
const owners = new WeakMap()

// The lens of one element. `data-glass-bezel` and `data-glass-strength`
// tune it.
export const GlassRefract = {
  mounted() {
    if (!wantsRefraction()) return
    const root = document.documentElement
    if (!root.hasAttribute("data-glass-refraction")) root.setAttribute("data-glass-refraction", "")
    owners.set(this.el, this)
    this.js().ignoreAttributes(this.el, ["style"])
    this.id = `glass-lens-${next++}`
    this.size = ""
    // Redraw the map when the element changes size, at most once a frame.
    this.observer = new ResizeObserver(() => {
      if (this.frame) return
      this.frame = requestAnimationFrame(() => {
        this.frame = 0
        this.draw()
      })
    })
    this.observer.observe(this.el)
  },
  destroyed() {
    if (!this.observer) return
    this.observer.disconnect()
    cancelAnimationFrame(this.frame)
    document.getElementById(this.id)?.remove()
    if (owners.get(this.el) !== this) return
    owners.delete(this.el)
    this.el.style.removeProperty("--glass-lens")
  },
  draw() {
    const box = this.el.getBoundingClientRect()
    const w = Math.max(1, Math.round(box.width))
    const h = Math.max(1, Math.round(box.height))
    const radius = parseFloat(getComputedStyle(this.el).borderTopLeftRadius) || 0
    const size = `${w}x${h}x${radius}`
    if (size === this.size) return
    this.size = size
    const bezel = Math.min(parseFloat(this.el.dataset.glassBezel) || 18, w / 2, h / 2)
    const strength = parseFloat(this.el.dataset.glassStrength) || 28

    let filter = document.getElementById(this.id)
    if (!filter) {
      filter = document.createElementNS(SVG, "filter")
      filter.id = this.id
      filter.setAttribute("filterUnits", "userSpaceOnUse")
      filter.setAttribute("primitiveUnits", "userSpaceOnUse")
      filter.setAttribute("color-interpolation-filters", "sRGB")
      const image = document.createElementNS(SVG, "feImage")
      image.setAttribute("result", "map")
      image.setAttribute("preserveAspectRatio", "none")
      const map = document.createElementNS(SVG, "feDisplacementMap")
      map.setAttribute("in", "SourceGraphic")
      map.setAttribute("in2", "map")
      map.setAttribute("xChannelSelector", "R")
      map.setAttribute("yChannelSelector", "G")
      filter.append(image, map)
      ensureDefs().appendChild(filter)
    }
    for (const [k, v] of [["x", 0], ["y", 0], ["width", w], ["height", h]]) {
      filter.setAttribute(k, v)
    }
    const image = filter.querySelector("feImage")
    for (const [k, v] of [["x", 0], ["y", 0], ["width", w], ["height", h]]) {
      image.setAttribute(k, v)
    }
    image.setAttribute("href", drawMap(w, h, radius, bezel))
    // A negative scale samples from inside the edge, which magnifies the
    // rim a little, as a convex edge does.
    filter.querySelector("feDisplacementMap").setAttribute("scale", -strength)
    this.el.style.setProperty("--glass-lens", `url(#${this.id})`)
  },
}
