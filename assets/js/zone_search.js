// Finding a time zone by part of its name, for the ZonePicker hook.
//
// A name and a search are compared in lower case, with underscores and
// runs of white space as one space, so "new york", "York" and "new_york"
// all find America/New_York. Joseph.Schedules.Zone.search_key/1 is the
// same on the server.
export const searchKey = text =>
  String(text).toLowerCase().replace(/[\s_]+/g, " ").trim()

// The zones that match `query`, best first, at most `limit` of them.
// `zones` is a list of {name, key} with key = searchKey(name). A zone
// whose last part (the city) starts with the search comes first, then one
// with any word that does, then the rest, each group in name order.
export const matchZones = (zones, query, limit = Infinity) => {
  const q = searchKey(query)
  if (q === "") return zones.slice(0, limit)

  const ranked = []
  for (const zone of zones) {
    const at = zone.key.indexOf(q)
    if (at < 0) continue
    const city = zone.key.slice(zone.key.lastIndexOf("/") + 1)
    let rank = 2
    if (city.startsWith(q)) rank = 0
    else if (at === 0 || [" ", "/", "-"].some(c => zone.key.includes(c + q))) rank = 1
    ranked.push({zone, rank})
  }
  ranked.sort((a, b) => a.rank - b.rank || (a.zone.name < b.zone.name ? -1 : 1))
  return ranked.slice(0, limit).map(r => r.zone)
}
