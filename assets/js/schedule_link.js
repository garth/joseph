// A link to one schedule. The Schedules page that the schedules overlay
// replaced was at /schedules, and linked one schedule as
// /schedules#schedule-<id>. The server redirects /schedules to
// /?schedules=1, and the browser keeps the fragment, so such a link
// arrives at /?schedules=1#schedule-<id>. The server never sees a
// fragment, so this turns it into ?schedule=<id> before the page connects,
// and the overlay's on_mount opens that schedule
// (JosephWeb.SchedulesComponent).
//
// Returns the address to put in place of href, or null to leave it.
export function scheduleLink(href) {
  const url = new URL(href)
  const match = url.hash.match(/^#schedule-([a-z0-9][a-z0-9_-]{0,63})$/)
  if (!match || url.searchParams.get("schedules") !== "1") return null
  url.hash = ""
  url.searchParams.set("schedule", match[1])
  return url.toString()
}
