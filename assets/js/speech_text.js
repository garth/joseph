// What of a message from Joseph is read aloud (read_aloud.js), taken from
// the message as the page shows it: the HTML JosephWeb.Markdown made of
// its Markdown.
//
//   * Code blocks are left out: a voice reading code helps nobody.
//   * Inline code is read, unless it is an address or a key.
//   * A link is read by its words, never its address, and a link whose
//     words are an address is left out. An address in the text is left out,
//     written out (https://…, www.…) or bare: a domain or a machine with a
//     path or a query (example.com/reset?token=…, localhost:4000/dev). A
//     domain alone, a file name and a file with a line number
//     (assist.js:93) are words, and are read.
//   * A key, a password's token or anything else shaped like one is never
//     read out: the voice says "a key, not read out" in its place, so that
//     the sentence still makes sense. Everyone in the room can hear it.
//     So is whatever a name such as API_KEY or password is given.
//     The whole of a commit's hash is left out without a word.
//   * Pictures and the boxes of a task list are left out.
//   * Each paragraph, heading, list item and table row is a sentence of its
//     own, so the voice pauses between them, and a table's cells are read
//     with commas between them.
//
// The speech is answered in pieces (chunks) of at most CHUNK characters,
// broken at the ends of sentences where it can be: Android's
// TextToSpeech takes at most 4000 characters at a time, and Chrome's
// speechSynthesis stops by itself in the middle of a long utterance.
//
// It needs nothing of the browser but the nodes it is given, which may be
// anything with nodeType, tagName, childNodes and nodeValue, so
// assets/test/speech_text.test.mjs tests it in node.

export const CHUNK = 280

const BLOCKS = new Set(["P", "LI", "H1", "H2", "H3", "H4", "H5", "H6", "BLOCKQUOTE", "TR", "DIV", "UL", "OL", "TABLE", "THEAD", "TBODY", "HR"])
const SKIPPED = new Set(["PRE", "IMG", "INPUT", "SCRIPT", "STYLE", "BUTTON", "SVG", "svg"])
const CELLS = new Set(["TD", "TH"])

// An address written out.
const ADDRESS = /\b(?:[a-z][a-z0-9+.-]*:\/\/|mailto:|www\.)[^\s<>()]*[^\s<>().,;:!?'"]/gi
const isAddress = text => /^\s*(?:[a-z][a-z0-9+.-]*:\/\/|mailto:|www\.)\S+\s*$/i.test(text)
// A bare address: a domain, localhost or an IP address, perhaps with a
// port, then a path or a query.
const BARE =
  /\b(?:localhost|\d{1,3}(?:\.\d{1,3}){3}|(?:[a-z0-9-]+\.)+[a-z]{2,})(?::\d+)?[/?][^\s<>()]*[^\s<>().,;:!?'"]?/gi

// What the voice says in place of a key.
export const UNREAD = "a key, not read out"

// The whole of a commit's hash.
const COMMIT = /\b(?=[0-9]*[a-f])[0-9a-f]{40}\b/g

// Shapes that are keys whatever they hold: a private key in PEM, a JSON Web
// Token (signed or encrypted) and the keys that well-known services mark
// with a prefix. What follows a prefix has a digit or a capital in it, or it
// is a name (npm_config_cache, sk-learn).
const MARKED = [
  /-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[^]*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|$)/g,
  /\beyJ[\w-]{8,}(?:\.[\w-]*){1,4}/g,
  /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/g,
  /\bAIza[\w-]{30,}/g,
  /\bya29\.[\w-]{16,}/g,
  /\bSG\.[\w-]{16,}\.[\w-]{16,}/g,
  /\b(?:gh[oprsu]_|github_pat_|gl[a-z]{2,8}-|npm_|pypi-|hf_|sk-|[prs]k_(?:live|test)_|whsec_|xox[a-z]-|xapp-|shp[a-z]{2}_|do[opr]_v1_|tskey-)(?=[\w-]*[A-Z0-9])[\w-]{16,}/g,
  /\bAGE-SECRET-KEY-1[A-Z0-9]{16,}/g,
]

// What a name such as API_KEY, "apiKey" or password is given, after an equals
// sign or a colon: the name, the sign with what stands around it, and the
// value, in quotes or up to the next space.
const NAMED = /(?<![\w-])([\w-]*(?:key|token|secret|password))(["']?\s*(?:=(?!=)|:)\s*)("[^"]+"|'[^']+'|[^\s"']+)/gi

// Whether that value is a key. After an equals sign, or a name no sentence
// has (API_KEY, apiKey), anything is, however short. "The key: press Enter"
// is a sentence, so after a plain word the value has to look like one.
function given(name, sign, value) {
  if (/^(?:true|false|nil|null|none)$/i.test(value) || value.startsWith("-----BEGIN")) return false
  const inCode = name.includes("_") || /[a-z](?:Key|Token|Secret|Password)$/.test(name)
  if (inCode || (sign.includes("=") && (!/\s/.test(sign) || name === name.toUpperCase()))) return true
  // Letters and digits, but no date, version or file name.
  return (
    /^(?=.*\d)(?=.*[a-z]).{6,}$/i.test(value) &&
    !/^v?\d+(?:\.\d|[-/]?[a-z]+[-/]?\d*$)/i.test(value) &&
    !/\.[a-z]{1,5}(?::\d+)?$/i.test(value)
  )
}

function named(all, name, sign, rest) {
  // The quote before it, and the sentence's own marks after it, are not its.
  const from = /["']/.test(rest[0]) ? 1 : 0
  let to = rest.length
  while (to > from && ".,;:!?)]}\"'".includes(rest[to - 1])) to--
  const value = rest.slice(from, to)
  return value && given(name, sign, value) ? name + sign + rest.slice(0, from) + UNREAD + rest.slice(to) : all
}

// Anything else long and jumbled.
const LONG = /[a-z0-9](?:[a-z0-9+/_-]{10,}[a-z0-9])={0,2}/gi

// Twelve to fifteen letters and digits with nothing between them, that go
// from one to the other three times or more and hold four digits, and no
// date: 20261226T1405Z is a time.
const mixed = part =>
  part.length >= 12 &&
  !/(?:19|20)\d{6}/.test(part) &&
  (part.match(/\d/g) || []).length >= 4 &&
  (part.match(/\d(?=[a-z])|[a-z](?=\d)/gi) || []).length >= 3

function jumbled(run) {
  if (run.split(/[^a-z0-9]+/i).some(mixed)) return true
  // Sixteen or more letters and digits with nothing between them, at least
  // four of them digits and one a letter.
  if (/(?<![a-z0-9])(?=(?:[a-z]*\d){4})(?=\d*[a-z])[a-z0-9]{16,}/i.test(run)) return true
  // With signs between them, as in Base64: capitals, small letters and, more
  // than once, a digit in the middle of letters, as no name or path has.
  return run.length >= 24 && /[a-z]/.test(run) && /[A-Z]/.test(run) && (run.match(/[a-z]\d(?=[a-z])/gi) || []).length > 1
}

function withoutKeys(text) {
  const plain = text.replace(NAMED, named).replace(COMMIT, "")
  const marked = MARKED.reduce((rest, shape) => rest.replace(shape, UNREAD), plain)
  return marked.replace(LONG, run => (jumbled(run) ? UNREAD : run))
}

const ELEMENT = 1
const TEXT = 3

const tag = node => (node.tagName || "").toUpperCase()

// The sentences of `root`, each a string.
export function sentences(root) {
  const pieces = []
  let current = ""
  const flush = () => {
    const piece = tidy(current)
    if (piece) pieces.push(piece)
    current = ""
  }
  const walk = node => {
    if (node.nodeType === TEXT) {
      current += node.nodeValue || ""
      return
    }
    if (node.nodeType !== ELEMENT && node.nodeType !== 11 && node.nodeType !== 9) return
    const name = tag(node)
    if (SKIPPED.has(name)) return
    if (name === "BR") {
      current += " "
      return
    }
    if (name === "A") {
      const words = textOf(node)
      if (!isAddress(words)) current += words
      return
    }
    if (name === "CODE") {
      const words = textOf(node)
      if (!isAddress(words)) current += words
      return
    }
    const block = BLOCKS.has(name)
    if (block) flush()
    if (CELLS.has(name) && current.trim() !== "") current += ", "
    for (const child of node.childNodes || []) walk(child)
    if (block) flush()
  }
  walk(root)
  flush()
  return pieces
}

function textOf(node) {
  if (node.nodeType === TEXT) return node.nodeValue || ""
  if (SKIPPED.has(tag(node))) return ""
  return Array.from(node.childNodes || [], textOf).join("")
}

// A piece with its addresses and keys gone, its white space made single, and a
// full stop at its end if it has nothing like one, so the voice stops
// there.
export function tidy(text) {
  const plain = withoutKeys(text.replace(ADDRESS, "").replace(BARE, "")).replace(/\s+/g, " ").replace(/\s+([,.;:!?])/g, "$1").trim()
  // A piece left with nothing to say, such as the comma of an empty cell.
  if (!/[\p{L}\p{N}]/u.test(plain)) return ""
  const clean = plain.replace(/^[,;:\s]+|[,;\s]+$/g, "")
  return /[.!?:;…]["')\]]?$/.test(clean) ? clean : `${clean}.`
}

// The sentences put together into pieces of at most `size` characters.
export function chunks(pieces, size = CHUNK) {
  const out = []
  let current = ""
  const add = part => {
    if (current === "") current = part
    else if (current.length + 1 + part.length <= size) current += " " + part
    else {
      out.push(current)
      current = part
    }
  }
  for (const piece of pieces) {
    for (const part of split(piece, size)) add(part)
  }
  if (current !== "") out.push(current)
  return out
}

// A piece too long for one chunk, broken at sentence ends, then at commas,
// then at spaces, and as a last resort anywhere.
function split(text, size) {
  if (text.length <= size) return [text]
  for (const at of [/(?<=[.!?…])\s+/, /(?<=[,;:])\s+/, /\s+/]) {
    const parts = text.split(at)
    if (parts.length > 1) {
      const joined = []
      let current = ""
      for (const part of parts) {
        if (current === "") current = part
        else if (current.length + 1 + part.length <= size) current += " " + part
        else {
          joined.push(current)
          current = part
        }
      }
      if (current !== "") joined.push(current)
      return joined.flatMap(part => split(part, size))
    }
  }
  const out = []
  for (let i = 0; i < text.length; i += size) out.push(text.slice(i, i + size))
  return out
}

// What is read aloud of `root`, as chunks.
export const speechOf = (root, size = CHUNK) => chunks(sentences(root), size)
