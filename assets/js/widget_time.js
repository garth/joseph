// The words for an instant `seconds` from now (negative for the past), as
// relative/3 in JosephWeb.WidgetComponents writes them. `duration` turns a
// number of seconds into words ("12 min", "1 h 05 min", "2 d 3 h"); the
// hooks pass the one in hooks.js.
export const whenText = (seconds, style, duration) => {
  if (style === "countdown") return seconds <= 0 ? "Reached" : `${duration(seconds)} to go`
  return seconds >= 0 ? `in ${duration(seconds)}` : `${duration(-seconds)} ago`
}
