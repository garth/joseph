// The dictated words in the message box, followed through the user's
// edits, for the correction chips and for learning what was misheard.
// A segment is {start, text}: where the words begin in the box's value and
// what they are now. Nothing here needs a browser; assets/test/segment.test.mjs
// tests it in node.

// Where the segment is after the box's value went from `before` to
// `after`: moved by an edit before it, the same after an edit behind it,
// with new text after an edit inside it, or null when an edit took in one
// of its edges. Typing that touches an edge belongs to the segment unless
// a space keeps it apart, so a word finished off by hand ("Glühwei" and
// then "n") counts as retyped.
export function follow(segment, before, after) {
  if (!segment) return null
  if (before === after) return segment
  const start = segment.start
  const end = start + segment.text.length

  let p = 0
  while (p < before.length && p < after.length && before[p] === after[p]) p++
  let q = 0
  while (q < before.length - p && q < after.length - p && before[before.length - 1 - q] === after[after.length - 1 - q]) q++
  const cut = before.length - q
  const typed = after.slice(p, after.length - q)
  const grown = after.length - before.length

  const ahead = cut < start || (cut === start && (p < start || typed === "" || /\s$/.test(typed)))
  if (ahead) return {start: start + grown, text: segment.text}

  const behind = p > end || (p === end && (cut > end || typed === "" || /^\s/.test(typed)))
  if (behind) return segment

  if (p >= start && cut <= end) return {start, text: after.slice(start, end + grown)}
  return null
}

// Whether the segment is still in `value` as it was.
export const intact = (segment, value) =>
  !!segment && value.slice(segment.start, segment.start + segment.text.length) === segment.text

// The box's value with the segment's words replaced by `text`, and the
// segment that holds them.
export function replace(value, segment, text) {
  const end = segment.start + segment.text.length
  return {value: value.slice(0, segment.start) + text + value.slice(end), segment: {start: segment.start, text}}
}

// Puts one correction back: change `index` of `changes` (each {from, to,
// at}, `at` counted from the segment's start) is turned from `to` back into
// `from`. Returns the new value, segment and changes (the undone one marked
// `undone`, the later ones moved), or null if the words are not there.
export function undo(value, segment, changes, index) {
  const change = changes[index]
  if (!intact(segment, value) || !change || change.undone) return null
  const at = change.at
  if (segment.text.slice(at, at + change.to.length) !== change.to) return null
  const text = segment.text.slice(0, at) + change.from + segment.text.slice(at + change.to.length)
  const delta = change.from.length - change.to.length
  const moved = changes.map((c, i) =>
    i === index ? {...c, undone: true} : c.at > at ? {...c, at: c.at + delta} : c
  )
  return {...replace(value, segment, text), changes: moved}
}

const PUNCTUATION = /^[\s"'“”‘’(),.;:!?]+|[\s"'“”‘’(),.;:!?]+$/g
const words = text => text.split(/\s+/).filter(w => w !== "")
const bare = list => list.join(" ").replace(PUNCTUATION, "")

// What the user retyped in dictated words: the one run of one to four
// words that changed between `dictated` and `current`, as {heard, meant},
// or null if nothing changed, more than one place changed or a run is
// longer. Punctuation at the run's edges is left out.
export function retyped(dictated, current) {
  const a = words(dictated)
  const b = words(current)
  let head = 0
  while (head < a.length && head < b.length && a[head] === b[head]) head++
  let tail = 0
  while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] === b[b.length - 1 - tail]) tail++
  const heard = a.slice(head, a.length - tail)
  const meant = b.slice(head, b.length - tail)
  if (heard.length < 1 || heard.length > 4 || meant.length < 1 || meant.length > 4) return null
  const pair = {heard: bare(heard), meant: bare(meant)}
  if (pair.heard === "" || pair.meant === "" || pair.heard.toLowerCase() === pair.meant.toLowerCase()) return null
  return pair
}
