// The server's sockets take only the origins it lists (JosephWeb.Origins),
// scheme, host and port exactly. A page opened at any other address, or an
// Android app built for one, loads and then never connects, with nothing
// to say why. The server lists the origins in the page (the joseph-origins
// meta tag, left out where the sockets take any origin, as in
// development), and this compares the page's own with them and, when it is
// not among them, says so at the top of the page, naming both and what to
// change.

// The origins the server takes, or null when it does not say.
export const listed = content => {
  if (typeof content !== "string") return null
  const origins = content.split(/\s+/).filter(Boolean)
  return origins.length > 0 ? origins : null
}

// Whether `here` (location.origin) is refused: only when the server named
// its origins and `here` is none of them.
export const refused = (here, origins) =>
  Array.isArray(origins) && origins.length > 0 && !origins.includes(here)

const either = origins => origins.join(" or ")

// The words of the warning, as {title, text}. `app` is true in the Android
// app, whose address is the one it was built with.
export const warning = ({here, origins, app}) => {
  const first = origins[0]
  if (app) {
    return {
      title: "This app cannot connect to the server",
      text:
        `The app was built for ${here}, but the server only accepts ${either(origins)}. ` +
        `Rebuild the app with -Pjoseph.url=${first}, or add ${here} to services.joseph.origins ` +
        `(JOSEPH_ORIGINS) on the server.`,
    }
  }
  return {
    title: "This page cannot connect to the server",
    text:
      `It is open at ${here}, but the server only accepts ${either(origins)}. ` +
      `Open it at ${first}, or add ${here} to services.joseph.origins (JOSEPH_ORIGINS) on the server.`,
  }
}

// Called once for each page load. Answers whether the page's origin was refused.
export function checkOrigin({doc = document, here = window.location.origin, app = false} = {}) {
  const origins = listed(doc.querySelector('meta[name="joseph-origins"]')?.getAttribute("content"))
  if (!refused(here, origins)) return false
  if (doc.getElementById("origin-warning")) return true

  const {title, text} = warning({here, origins, app})
  const box = doc.createElement("div")
  box.id = "origin-warning"
  box.setAttribute("role", "alert")
  box.className =
    "origin-warning glass-solid fixed inset-x-3 z-[100] mx-auto max-w-xl rounded-2xl p-4 text-sm text-ink shadow-lg"
  const heading = doc.createElement("p")
  heading.className = "font-semibold"
  heading.textContent = title
  const body = doc.createElement("p")
  body.className = "mt-1 text-ink-muted"
  body.textContent = text
  box.append(heading, body)
  doc.body.prepend(box)
  return true
}
