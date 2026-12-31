// Written by the Joseph server for one session (see Joseph.Harness.OpenCode).
// It tells the server where the agent's turns begin and end, and decides
// or passes on the agent's permission questions. It also keeps every request
// of the session, and of its subagents, on the one model it was given.
import { spawn, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { existsSync, lstatSync, readFileSync, readdirSync, realpathSync, rmSync, statSync } from "node:fs"
import { homedir } from "node:os"
import { delimiter, dirname, isAbsolute, join, resolve } from "node:path"

const JOSEPH = __JOSEPH__

// Runs a program with `input` as JSON on its standard input, and gives its
// exit status and what it printed. It never throws.
function run(command, args, input) {
  return new Promise((resolve) => {
    let out = ""
    let child
    try {
      child = spawn(command, args, { stdio: ["pipe", "pipe", "ignore"] })
    } catch {
      return resolve({ code: -1, out })
    }
    child.stdout.on("data", (chunk) => (out += chunk))
    child.on("error", () => resolve({ code: -1, out }))
    child.on("close", (code) => resolve({ code, out }))
    child.stdin.on("error", () => {})
    child.stdin.end(JSON.stringify(input ?? null))
  })
}

// Signals go one at a time, in the order they happened. One that could
// not be sent, because the server was restarting for longer than `joseph
// signal` waits for it, say, is tried again after each of these pauses,
// and then after the last of them for as long as it takes: a signal given
// up would leave the server thinking a turn still runs, or never ran. The
// signals after it wait for it.
const RETRY = JOSEPH.signal_retry ?? [2000, 10000, 30000]
let signals = Promise.resolve()

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

async function send(event, data) {
  for (let attempt = 0; ; attempt++) {
    const { code } = await run(JOSEPH.cli, ["signal", event], data)
    if (code === 0) return
    await sleep(RETRY[Math.min(attempt, RETRY.length - 1)] ?? 30000)
  }
}

function signal(event, data) {
  signals = signals.then(() => send(event, data)).catch(() => {})
  return signals
}

function model(info) {
  if (!info || !info.providerID || !info.id) return {}
  const used = { model: `${info.providerID}/${info.id}` }
  if (info.variant) used.effort = info.variant
  return used
}

// The name the web app gives what a question is about (the resources), by
// the kind of action: a shell command, an address, a search, or a path.
const RESOURCE = { shell: "command", webfetch: "url", websearch: "query", grep: "pattern", glob: "pattern" }

// The input of each tool call that has begun and not ended. A question
// about a shell command names only the commands OpenCode found in it, not
// what joins them, while the call has the command as the agent wrote it.
// No more than KEPT are kept, in case the end of one is never told. Some
// models use a call's id again in a later message, so the key names the
// session and the message too: another call's command must never be shown.
const KEPT = 200
const calls = new Map()
const callKey = (session, message, id) => JSON.stringify([session, message, id])

function remember(type, data) {
  const key = callKey(data.sessionID, data.assistantMessageID, data.id)

  if (type === "session.tool.called") {
    calls.set(key, { session: data.sessionID, input: data.input })
    if (calls.size > KEPT) calls.delete(calls.keys().next().value)
  } else if (type === "session.tool.success" || type === "session.tool.failed") {
    const ended = calls.get(key)
    calls.delete(key)
    if (typeof ended?.input?.command === "string" && !called(ended.session, ended.input.command)) {
      drop((one) => one.asked === ended.input.command && sessionOf(one) === ended.session)
    }
  }
}

const called = (session, command) =>
  [...calls.values()].some((call) => call.session === session && call.input?.command === command)

// The shell commands OpenCode is about to run. Another plugin may change a
// command, or the folder it runs in, after the agent asked for it, and
// OpenCode asks about it once they have all had their turn. The object it
// gives a plugin is the one it then runs the command from, so this keeps
// the object, and reads it when the question comes. `asked` is the command
// as it was before. OpenCode names the session in the command's
// environment, and names no call.
let running = []
const sessionOf = (one) => one.invocation.env?.OPENCODE_SESSION_ID

function hold(invocation) {
  if (!invocation || typeof invocation !== "object") return
  running.push({ invocation, asked: invocation.command })
  if (running.length > KEPT) running.shift()
}

function drop(which) {
  running = running.filter((one) => !which(one))
}

// The command this question is about, taken from the ones OpenCode is
// about to run, or null when more than one could be meant. A question that
// belongs to no call, such as a schedule's, is about none of them.
function take(event) {
  const { sessionID, resources } = event
  const command = commandOf(event)?.command
  if (!command || !sessionID || !resources?.length) return null

  const found = running.filter(
    (one) =>
      sessionOf(one) === sessionID &&
      typeof one.invocation.command === "string" &&
      resources.every((part) => one.invocation.command.includes(part)) &&
      // Not one that another call, running beside this one, asked for.
      (one.asked === command || !called(sessionID, one.asked)),
  )
  const kinds = new Set(found.map(({ invocation }) => JSON.stringify([invocation.command, invocation.cwd])))
  if (kinds.size !== 1) return null
  drop((one) => one === found[0])
  return found[0].invocation
}

// The folder OpenCode works in (see `setup`).
let folder = null

function resolved(path) {
  if (typeof path !== "string" || !path) return folder
  return folder ? resolve(folder, path) : path
}

// What a permission question is about, as the web app shows it: what the
// tool told OpenCode (such as a description, or the diff of an edit), the
// resources under their name, and `cwd`, the folder it happens in. What
// the tool told OpenCode is never replaced by the call's own input.
// A shell command has a `cwd` only when the plugin has the command that will
// run, since another plugin may have changed the folder.
//
// A shell command has one of these too:
//   whole: true  the command is the one that will run. `requested` is what
//                the agent asked for, when that was different, and
//                `requested_cwd` the folder, when that was.
//   evaluated    what OpenCode checked, beside the command the agent asked
//                for, which may not be what will run.
//   partial      only the commands OpenCode found were to be had.
function request(event, final) {
  const resources = event.resources ?? []
  const input = event.metadata && typeof event.metadata === "object" ? { ...event.metadata } : {}
  const key = RESOURCE[event.action] ?? "path"
  const asked = { tool_name: event.action, tool_input: input }
  if (key === "command") return shell(asked, resources, commandOf(event), final)
  if (folder) asked.cwd = folder

  if (key in input) {
    if (resources.length !== 1 || resources[0] !== input[key]) asked.evaluated = resources
  } else if (resources.length === 1) input[key] = resources[0]
  else input[key === "path" ? "paths" : key] = resources

  return asked
}

// The input of the call a question is about, when it has a command.
function commandOf(event) {
  const { type, messageID, id } = event.source ?? {}
  const call = type === "tool" ? calls.get(callKey(event.sessionID, messageID, id))?.input : null
  return typeof call?.command === "string" && call.command ? call : null
}

function shell(asked, resources, call, final) {
  const command = call?.command
  const told = asked.tool_input
  if (command) asked.tool_input = { ...call, ...told }
  const input = asked.tool_input

  if (final) {
    if (typeof final.cwd === "string") {
      // OpenCode resolves the folder only after the question.
      asked.cwd = resolved(final.cwd)
      const before = resolved(call.workdir)
      if (before && before !== asked.cwd) asked.requested_cwd = before
      if (!("workdir" in told)) delete input.workdir
    }
    if ("command" in told && told.command !== final.command) asked.evaluated = [told.command]
    input.command = final.command
    asked.whole = true
    if (command !== final.command) asked.requested = command
  } else if (command) {
    if (input.command !== command) asked.requested = command
    asked.evaluated = resources
  } else {
    if (!("command" in told)) input.command = resources.join("\n")
    asked.partial = true
  }
  return asked
}

async function forcePush(event) {
  if (!JOSEPH.force_push_script || event.action !== "shell") return null

  for (const command of event.resources ?? []) {
    const { code, out } = await run("sh", [JOSEPH.force_push_script], {
      toolName: "shell",
      toolArgs: { command },
    })

    // The check always ends with status 0. Any other status means it did
    // not run to the end, and a command nobody checked is refused.
    if (code !== 0) return "The check for force pushes could not run, so this command was refused."

    if (out.trim()) {
      try {
        return JSON.parse(out).permissionDecisionReason || "Force pushes are switched off."
      } catch {
        return "Force pushes are switched off."
      }
    }
  }

  return null
}

// Every tool call is asked about here first, and OpenCode waits for the
// answer. So the signals of the turn so far reach the server before the
// tool runs: otherwise a turn_started still on its way would arrive after
// a request_input the turn made, and take the session out of waiting.
// The pause lets an event OpenCode has just published be handled first.
// A signal the server cannot take is tried again for as long as it takes,
// so the tool waits for the signals only as long as their first tries
// last (`signal_settle`), and then goes ahead.
const SETTLE = JOSEPH.signal_settle ?? 45000

// Signals a turn's start that is still held for its first step (see
// `setup`); a tool call always comes after one, but nothing is lost if not.
let started = () => {}

async function delivered() {
  await new Promise((resolve) => setImmediate(resolve))
  started()
  let timer
  await Promise.race([signals, new Promise((resolve) => (timer = setTimeout(resolve, SETTLE)))])
  clearTimeout(timer)
}

// An OpenCode without this hook still asks, and the request then shows what
// OpenCode checked beside what the agent asked for.
async function watchShell(ctx) {
  try {
    await ctx.shell?.hook("create.before", hold)
  } catch {}
}

// The user's personal Claude Code files (`JOSEPH.personal`, files and
// folders), whose text no request may hold. OpenCode is told not to read
// them, but a setting or a link can still lead it to one, and what it read
// once it keeps in its database and sends again. So a request is compared
// with the text of the files, whatever is around it.
const personal = new Set(JOSEPH.personal ?? [])

function real(path) {
  try {
    return realpathSync(path)
  } catch {
    return null
  }
}

const inside = (path, dir) => path === dir || path.startsWith(dir === "/" ? dir : dir + "/")

function isPersonal(path) {
  for (const own of JOSEPH.personal ?? []) {
    const now = real(own)
    if (now) personal.add(now)
  }
  const names = [resolve(path), real(path)].filter(Boolean)
  return names.some((name) => [...personal].some((own) => inside(name, own)))
}

// It has no quotes in it, so that it stays as it is inside a shell command.
const NOTE = "The Joseph server left out text here"
const LEFT_OUT = `(${NOTE} because it comes from the personal Claude Code files of the user, which OpenCode tasks do not send to a model. The file itself is unchanged. Reading or editing that text needs another harness.)`

// The rule, for one text of a request:
//
// 1. Texts are compared by their runs of RUN words, without case, spacing and
//    punctuation, so a new line end, indent, quote or diff mark hides nothing. A
//    word is a file's when it is in a run that the file has. A file of SHORT words
//    or more, and fewer than RUN, is one run; a shorter one says too little to be
//    told from other text.
// 2. Each personal file is counted by itself. Its words are one quote as long as
//    no more than RUN others come between them, such as the file names in a
//    search's result. A run that comes again in a quote is not counted again.
// 3. In the instructions every quote is too long. In what the user, the agent or a
//    tool wrote, one is from QUOTE words, or with all of what a shorter file says.
// 4. A word is shared when it is in a run that a file for OpenCode to read has too
//    (see `share`). It counts, and it stays. The file's other words are cut from a
//    quote that is too long, with the marks and numbers between them, and the
//    numbers the file has right before and after them (see `beside`). Words that
//    are not the file's stay, in the quote and around it.
// 5. A file that something was cut from is stored whole, as hashes, with what is
//    shared and what it said before. So a later launch counts as this one does.
const RUN = 8
const SHORT = 4
const QUOTE = 40

// What a search puts before each line it gives: a path with a line number or
// without one, or the "Line 12:" of OpenCode's own search.
const PREFIX =
  /(?:^|\\n)(?: *Line \d+:|([^\n:\\]*?\.\w+(?=-\d+-)|[^\n:\\]+(?=:\d+:)|[^\n:\\]{0,999}[/.][^\s:\\]{0,255}(?=:)|(?:[^\s:\\]*\/)?[^\s:/\\]*?\.\w+(?=-))(?:[:-]\d+)?[:-])/gm

// A text with a blank for each such prefix, so that a search's lines are
// compared as the lines of the file they are from. The first line from a file
// keeps its path, so what comes from two files is not read as one.
function unprefixed(text) {
  let last = null
  return text.replace(PREFIX, (prefix, path = last) => {
    const again = path === last
    last = path
    return again ? " ".repeat(prefix.length) : prefix
  })
}

function hash(word) {
  let code = 0x811c9dc5
  for (const char of word) code = Math.imul(code ^ char.codePointAt(0), 0x01000193)
  return code
}

// A number of up to five figures that labels a line: `12:`, `12-`, `12|` or a tab
// after it, as in numbered output, or `2.` and `2)` in a list. A path can come
// before a line's label, and a list's label can come after it.
const LINE_START = /(?:^|\n|\\n)(?:[^\s:]*[/.][^\s:]*[:-])?[^\p{L}\p{N}\n]*(?:\p{N}+(?:[:|-]|\t|\\t)[^\p{L}\p{N}\n]*)?$/u
const LABELS = /^(?: *[:|)│→]|-|\t|\\t|\.\s)/

// The words of a text, as numbers, and where each begins and ends. An escape
// such as \n, in JSON inside a text, is no part of a word. Figures are kept
// apart, by the number of words before them, because OpenCode numbers the
// lines of a file it reads. The code of one that labels a line is negative.
function words(text) {
  const found = { codes: [], from: [], to: [], figures: new Map() }
  const plain = unprefixed(text)
  for (const { 0: word, index } of plain.matchAll(/\\[nrt]|[\p{L}\p{N}]+/gu)) {
    if (word[0] === "\\") continue
    const to = index + word.length
    if (/^\p{N}+$/u.test(word)) {
      const label =
        word.length <= 5 &&
        LABELS.test(plain.slice(to, to + 9)) &&
        LINE_START.test(plain.slice(Math.max(0, index - 40), index))
      const code = hash(word) >>> 0
      const place = found.codes.length
      if (!found.figures.has(place)) found.figures.set(place, [])
      found.figures.get(place).push({ code: label ? -code - 1 : code, from: index, to })
      continue
    }
    found.codes.push(hash(word.toLowerCase()))
    found.from.push(index)
    found.to.push(to)
  }
  return found
}

// How many of a text's `figures` at the edge of a cut go with it, counted from
// the cut: those the personal file has there too (`own`), in the same order. A
// label belongs to what comes after it, so one that follows a cut stays, unless
// one of the file's own figures is on the line it labels. Of figures joined as in
// 12,24,30 all go or none.
function beside(text, figures, own, after) {
  const plain = (code) => (code < 0 ? -code - 1 : code)
  const joined = (a, b) => a.code >= 0 && b.code >= 0 && /^[.,:/-]$/.test(text.slice(Math.min(a.to, b.to), Math.max(a.from, b.from)))
  const theirs = after ? own.filter((code) => code >= 0) : own.map(plain).reverse()
  const ours = after ? figures : [...figures].reverse()
  let [same, count] = [0, 0]
  for (const [i, { code }] of ours.entries()) {
    if (same < theirs.length && theirs[same] === (after ? code : plain(code))) [same, count] = [same + 1, i + 1]
    else if (code >= 0) break
  }
  while (count > 0 && count < ours.length && joined(ours[count - 1], ours[count])) count--
  return ours[count - 1]
}

function print(codes, start, length) {
  let [a, b] = [length, 0]
  for (let i = start; i < start + length; i++) {
    a = Math.imul(a ^ codes[i], 0x01000193)
    b = Math.imul(b + codes[i], 0x85ebca6b) ^ (b >>> 13)
  }
  return (a >>> 0) * 0x200000 + (b >>> 11)
}

// A file that is gone, or that this user cannot read, OpenCode cannot read
// either. Any other failure stops the request.
function unlessGone(read, otherwise) {
  try {
    return read()
  } catch (error) {
    if (["ENOENT", "ENOTDIR", "EACCES", "EPERM", "ELOOP"].includes(error?.code)) return otherwise
    throw error
  }
}

// What tells one state of a file from another, or null when it is no file.
function stamp(path) {
  const stat = unlessGone(() => statSync(path), null)
  return stat?.isFile() ? `${stat.ino} ${stat.size} ${stat.mtimeMs} ${stat.ctimeMs}` : null
}

const contents = (path) => unlessGone(() => readFileSync(path, "utf8"), "")

// Every Markdown file in a folder, and in the folders in it. A folder with a
// dot before its name holds no skill or rule in use.
function markdown(path, above = []) {
  const at = unlessGone(() => realpathSync(path), null)
  if (!at || above.includes(at)) return []
  const entries = unlessGone(() => readdirSync(at, { withFileTypes: true }), [])
  return entries.flatMap((entry) => {
    const file = join(at, entry.name)
    if (/\.(md|mdc|markdown)$/i.test(entry.name)) return [file]
    return entry.isFile() || entry.name.startsWith(".") ? [] : markdown(file, [...above, at])
  })
}

// What a personal file says at one time, as hashes: its runs in order, the words
// that make a quote of it too long, and the figures in or beside each run, by the
// number of the run and of the words of it before them.
function stateOf(file, text) {
  const { codes, figures } = words(text)
  const length = Math.min(RUN, codes.length)
  if (length < SHORT) return null
  const runs = []
  for (let i = 0; i + length <= codes.length; i++) runs.push(print(codes, i, length))
  const numbers = []
  for (const [place, list] of figures)
    for (let i = Math.max(0, place - length); i <= place && i < runs.length; i++)
      numbers.push([i, place - i, list.map(({ code }) => code)])
  return { file, length, need: Math.min(QUOTE, new Set(runs).size + length - 1), runs, numbers }
}

// Everything the personal files say, or said before: the session may hold the
// text as it was. `known` has the sources of each run. All that one file ever said
// is a source, and each of its states of fewer than QUOTE words is one as well.
const states = new Map()
const sources = new Map()
const known = new Map()
const lengths = new Set([RUN])
const numbersOf = new Map()

function know(id, state) {
  if (!state || states.has(id)) return
  states.set(id, state)
  lengths.add(state.length)
  if (!sources.has(state.file)) sources.set(state.file, { file: state.file, need: QUOTE })
  const mine = [sources.get(state.file)]
  if (state.need < QUOTE) mine.push({ file: state.file, need: state.need })
  for (const key of state.runs) {
    const before = known.get(key)
    if (before === mine) continue
    known.set(key, before ? [...new Set([...before, ...mine])] : mine)
  }
  for (const [run, offset, codes] of state.numbers) {
    const key = state.runs[run]
    if (!numbersOf.has(key)) numbersOf.set(key, [])
    numbersOf.get(key).push([offset, codes])
  }
}

const digest = (...parts) => createHash("sha256").update(parts.join("\0")).digest("hex").slice(0, 24)

// The runs of a text that a personal file has too, and where each begins.
function matches(codes) {
  const found = []
  for (let i = 0; i < codes.length; i++) {
    for (const length of lengths) {
      if (i + length > codes.length) continue
      const key = print(codes, i, length)
      if (known.has(key)) found.push([key, i, length])
    }
  }
  return found
}

// The files each personal file names with @, which Claude Code reads as part
// of it. They can change when the file that names them does not.
const imports = new Map()
const learnt = new Map()

function learn(paths) {
  const all = new Set(paths)
  for (let depth = 0, next = paths; depth <= 5 && next.length; depth++) {
    next = next.flatMap((path) => {
      const mark = stamp(path)
      if (mark !== null && learnt.get(path) !== mark) {
        const text = contents(path)
        learnt.set(path, mark)
        const id = digest(path, text)
        if (!states.has(id)) know(id, stateOf(digest(path), text))
        const names = [...text.matchAll(/(?:^|\s)@((?:~\/|\.{0,2}\/)?[\w./-]*\w)/g)].map(([, name]) => name)
        imports.set(
          path,
          names.map((name) => (name.startsWith("~/") ? join(homedir(), name.slice(2)) : resolve(dirname(path), name))),
        )
      }
      return (imports.get(path) ?? []).filter((name) => !all.has(name) && all.add(name))
    })
  }
}

// The nearest folder with a .git, whatever is in that, from this one up to the
// first of the `ceilings`, which is not looked in.
function repository(path, ceilings) {
  try {
    lstatSync(join(path, ".git"))
    return path
  } catch (error) {
    if (!["ENOENT", "ENOTDIR"].includes(error?.code)) return path
  }
  const up = dirname(path)
  return path === up || ceilings.includes(up) ? null : repository(up, ceilings)
}

// The project's Markdown files in git, or none when the project is in no
// repository. Git failing in any other way stops the request: without the list,
// the project's own instructions could be taken out as personal text. Git passes
// over a damaged .git, and says that there is none or takes one further up. So
// this looks for it too, and git may look no further than it, nor further than
// the caller's own GIT_CEILING_DIRECTORIES allows.
function tracked(project) {
  const endings = [":(icase)*.md", ":(icase)*.mdc", ":(icase)*.markdown"]
  const ceilings = (process.env.GIT_CEILING_DIRECTORIES ?? "")
    .split(delimiter)
    .filter(isAbsolute)
    .map((path) => unlessGone(() => realpathSync(path), path))
  const top = repository(project, ceilings)
  if (top) ceilings.push(dirname(top))
  const git = spawnSync("git", ["-c", "core.fsmonitor=false", "ls-files", "-z", "--", ...endings], {
    cwd: project,
    encoding: "utf8",
    env: { ...process.env, LC_ALL: "C", GIT_CEILING_DIRECTORIES: ceilings.join(delimiter) },
    maxBuffer: 64 * 1024 * 1024,
    timeout: JOSEPH.git_timeout ?? 10_000,
  })
  const said = (git.stderr ?? "").trim()
  if (git.error || git.status !== 0) {
    if (!git.error && !top && /not a git repository|must be run in a work tree/.test(said)) return []
    throw new Error(`git could not list the project's files (${git.error?.message ?? (said || git.signal || git.status)})`)
  }
  return git.stdout
    .split("\0")
    .filter(Boolean)
    .map((name) => unlessGone(() => realpathSync(join(project, name)), null))
    .filter((path) => path && inside(path, project))
}

// What a personal file shares with one that is for OpenCode to read is not
// taken out: the Markdown files the project has in git, the skills on offer,
// the user's own rules for OpenCode and the server's instructions. What counts
// is what those files say now. Of each, only the runs a personal file has too
// are kept, so it is read again when it changes and when more runs are known.
let offered = []
let allowed = new Map()

function share() {
  const { OPENCODE_CONFIG_DIR: own, XDG_CONFIG_HOME: base } = process.env
  const rules = join(own || join(base || join(homedir(), ".config"), "opencode"), "AGENTS.md")
  const server = JOSEPH.first ? [join(dirname(JOSEPH.first), "instructions.md")] : []
  const paths = [rules, ...offered, ...server].concat(JOSEPH.project ? tracked(JOSEPH.project) : [])

  const now = new Map()
  for (const path of paths) {
    const mark = isPersonal(path) ? null : stamp(path)
    if (mark === null) continue
    const last = allowed.get(path)
    const same = last?.mark === mark && last.size === known.size
    const keys = same ? last.keys : matches(words(contents(path)).codes).map(([key]) => key)
    now.set(path, { mark, size: known.size, keys })
  }
  allowed = now
  return new Set([...now.values()].flatMap(({ keys }) => keys))
}

// What one check needs: the files it has cut something from, and the runs that are
// shared, which are looked up only when a quote is too long.
function comparison() {
  let shared = null
  return { files: new Set(), shared: () => (shared ??= share()) }
}

// The quotes in a text, one source at a time: how many words count, and where
// they are.
function quotes(found) {
  const all = []
  const open = new Map()
  for (const [key, start, length] of found) {
    for (const source of known.get(key)) {
      let quote = open.get(source)
      if (!quote || start > quote.end + RUN) {
        all.push((quote = { source, count: 0, end: start, seen: new Set(), parts: [] }))
        open.set(source, quote)
      }
      const end = Math.max(quote.end, start + length)
      if (!quote.seen.has(key)) quote.count += end - Math.max(quote.end, start)
      quote.seen.add(key)
      const part = quote.parts.at(-1)
      if (part && start <= part.end) part.end = end
      else quote.parts.push({ start, end })
      quote.end = end
    }
  }
  return all
}

// Where the personal text is that has to go from a text, by the rule above: from
// every quote when `strict`, and otherwise from those that are too long.
function personalIn(text, strict, cut) {
  const { codes, from, to, figures } = words(text)
  const found = matches(codes)
  const long = quotes(found).filter(({ source, count }) => strict || count >= source.need)
  if (long.length === 0) return []

  const shared = cut.shared()
  const stays = new Uint8Array(codes.length)
  for (const [key, start, length] of found) if (shared.has(key)) stays.fill(1, start, start + length)
  const goes = new Uint8Array(codes.length + 1)
  for (const { source, parts } of long)
    for (const { start, end } of parts)
      for (let i = start; i < end; i++)
        if (!stays[i]) {
          goes[i] = 1
          cut.files.add(source.file)
        }

  const runs = new Map()
  for (const [key, start, length] of found) runs.set(start, [...(runs.get(start) ?? []), [key, length]])
  // The last figure that goes at one end of a cut, whose word there is `word`.
  const edge = (place, word) => {
    const list = figures.get(place)
    let last
    for (let start = place - RUN; list && start <= word; start++)
      for (const [key, length] of runs.get(start) ?? [])
        for (const [offset, own] of numbersOf.get(key) ?? []) {
          if (start + length <= word || start + offset !== place) continue
          const figure = beside(text, list, own, word < place)
          if (figure && (!last || (word < place ? figure.to > last.to : figure.from < last.from))) last = figure
        }
    return last
  }

  const cuts = []
  for (let start = 0, end; start < codes.length; start = end + 1) {
    for (end = start; goes[end]; ) end++
    if (end > start) cuts.push([edge(start, start)?.from ?? from[start], edge(end, end - 1)?.to ?? to[end - 1]])
  }
  return cuts
}

// A text with the note in place of each part that has to go.
function without(text, strict, cut) {
  let [kept, at] = ["", 0]
  for (const [from, to] of personalIn(text, strict, cut)) {
    kept += text.slice(at, from) + LEFT_OUT
    at = to
  }
  return kept + text.slice(at)
}

// An object or a list with each thing in it changed, and the same one when none is.
function through(value, change) {
  if (typeof value !== "object" || value === null || ArrayBuffer.isView(value)) return value
  const next = Array.isArray(value) ? [...value] : { ...value }
  let changed = false
  for (const name of Object.keys(value)) {
    next[name] = change(value[name], name)
    changed ||= next[name] !== value[name]
  }
  return changed ? next : value
}

// A value with every text in it changed. A text that is one name, path or
// address, such as the name of the tool in a call, has to stay as it is.
const NAME = /^[\w./:@~-]*$/

function each(value, change) {
  if (typeof value === "string") return NAME.test(value) ? value : change(value)
  return through(value, (inner) => each(inner, change))
}

// A tool with the texts changed that describe it and its arguments. The rest of
// its schema says which arguments are right, and has to stay as it is. What
// `properties` and the like hold goes by names of the tool's own, which can be
// any of these words.
const DESCRIBES = ["title", "description", "markdownDescription", "$comment"]
const NAMED = ["properties", "patternProperties", "dependentSchemas", "$defs", "definitions"]
const VALUES = ["enum", "const", "default", "examples"]

function described(value, change, named = false) {
  return through(value, (inner, name) => {
    if (named) return described(inner, change)
    if (typeof inner === "string") return DESCRIBES.includes(name) ? change(inner) : inner
    return VALUES.includes(name) ? inner : described(inner, change, NAMED.includes(name))
  })
}

// What the files said that something was cut from in this session's requests, kept
// with OpenCode's own data, so that a later launch knows it when they have changed
// by then.
const RECORD = `personal/${JOSEPH.session}`
let record = null

async function recorded(ctx) {
  const before = (await ctx.storage.get(RECORD)) ?? []
  for (const [id, state] of before) know(id, state)
  return new Set(before.map(([id]) => id))
}

// Takes the personal files out of a request, as the last thing before
// OpenCode sends it. An error here ends the turn with nothing sent.
async function screen(ctx, event) {
  const stored = await (record ??= recorded(ctx))
  learn((JOSEPH.personal ?? []).flatMap((path) => [path, ...markdown(path)]))
  if (known.size === 0) return

  const cut = comparison()
  const strict = (text) => without(text, true, cut)
  const lenient = (text) => without(text, false, cut)

  event.system = each(event.system ?? [], strict)
  // OpenCode's own messages are news of changed instructions, and a
  // subfolder's AGENTS.md.
  event.messages = (event.messages ?? []).map((message) =>
    each(message, message.role === "system" || message.metadata?.instruction ? strict : lenient),
  )
  // A provider that takes the instructions apart from the messages may have
  // its own copy of them here.
  for (const [name, value] of Object.entries(event.options ?? {})) event.options[name] = each(value, strict)
  for (const [name, tool] of Object.entries(event.tools ?? {})) event.tools[name] = described(tool, strict)

  const more = [...states].filter(([id, { file }]) => cut.files.has(file) && !stored.has(id))
  if (more.length === 0) return
  for (const [id] of more) stored.add(id)
  await ctx.storage.set(RECORD, [...states].filter(([id]) => stored.has(id)))
}

// Whether a skill is a personal one, or one of the project's that is a link
// out of the project.
function kept(skill) {
  if (typeof skill.path !== "string" || !skill.path.startsWith("/")) return true
  if (isPersonal(skill.path)) return false
  const project = JOSEPH.project
  if (!project || !inside(resolve(skill.path), project)) return true
  const path = real(skill.path)
  return path !== null && inside(path, project)
}

function screenSkills(skills) {
  offered = []
  for (const skill of [...skills.list()]) {
    let keep = false
    try {
      keep = kept(skill)
    } catch {}
    if (!keep) skills.remove(skill.id)
    else if (skill.path?.startsWith("/")) offered.push(skill.path)
  }
}

async function keepPersonal(ctx) {
  const checked = async (event) => {
    try {
      await screen(ctx, event)
    } catch (error) {
      // The next request starts from what is stored.
      record = null
      throw new Error(
        `The Joseph server could not check this request for the user's personal files, so nothing was sent to a model: ${error?.message ?? error}`,
      )
    }
  }
  for (const name of ["context", "compaction", "generate", "title"]) await ctx.session?.hook(name, checked)

  // OpenCode adds its skills in the order its plugins asked to, and its own
  // come after this one. They are all there before a message's hook runs, and
  // that runs before the skills are read, so asking again at each message
  // keeps this the last.
  let last = null
  await ctx.session?.hook("prompt", async () => {
    const next = await ctx.skill?.transform(screenSkills)
    const before = last
    last = next
    await before?.dispose?.()
  })
}

// Whether a text holds the note's first words, or all of it, however its lines
// are broken.
const flat = (text) => text.replace(/(?:\\[nrt]|\s)+/g, " ")
const count = (text, part) => flat(text).split(part).length - 1
const begun = (text) => count(text, NOTE) > 0
const noted = (text) => count(text, LEFT_OUT) > 0

// The files a command names that hold such text. A name is taken from the folder
// the command runs in, and from each folder it names.
function hiding(text, from) {
  const names = text.split(/[\s"'`=<>|&;()]+/).map((name) => name.replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, homedir()))
  const stat = (path) => {
    try {
      return statSync(path)
    } catch {}
  }
  const folders = [from, ...names.map((name) => resolve(from, name)).filter((path) => stat(path)?.isDirectory())]
  const paths = new Set(folders.flatMap((folder) => names.map((name) => resolve(folder, name))))
  return [...paths].some((path) => stat(path)?.isFile() && personalIn(contents(path), false, comparison()).length > 0)
}

// What an edit does to a file: each line before it, with whether it goes, the
// whole text after it, because the lines it adds can complete what is there, and
// those lines. Without a file to read, or the numbers of the lines, the lines the
// patch has around the change have to do.
function change({ file, patch = "" }) {
  const path = typeof file === "string" && file ? resolved(file) : null
  const numbered = /^@@ -\d/m.test(patch)
  const whole = numbered && path?.startsWith("/") && stamp(path) !== null
  const old = whole ? contents(path).split("\n") : []
  const [before, after, added] = [[], [], []]
  const upTo = (line) => {
    for (const text of old.slice(before.length, line)) {
      before.push([text, false])
      after.push(text)
    }
  }

  let inside = !numbered
  for (const line of patch.split("\n")) {
    const [, start, length] = /^@@ -(\d+)(?:,(\d+))? /.exec(line) ?? []
    if (start) upTo(length === "0" ? +start : start - 1)
    inside ||= start !== undefined
    if (start || !inside || !/^[ +-]/.test(line)) continue
    const text = line.slice(1)
    if (line[0] !== "+") before.push([old[before.length] ?? text, line[0] === "-"])
    if (line[0] !== "-") after.push(text)
    if (line[0] === "+") added.push(text)
  }
  upTo(old.length)
  return { before, after: after.join("\n"), added: added.join("\n") }
}

// Whether an edit takes away personal text: all there is when `strict`, and
// otherwise only what is cut from the file when it is read.
function takes({ before }, strict) {
  const cuts = personalIn(before.map(([line]) => line).join("\n"), strict, comparison())
  let at = 0
  return before.some(([line, goes]) => {
    const from = at
    at += line.length + 1
    return goes && cuts.some((cut) => cut[0] < from + line.length && cut[1] > from)
  })
}

// An agent that was not shown all of a file must not write what it saw back
// over it. So a personal file that is there is not edited, nor is another file
// where the edit takes away text the agent was not shown. The whole note is not
// written anywhere, and its first words, which this code has too, only where
// no personal text makes way for them. A shell command is refused for the whole
// note, and for its first words when it names a file with text to lose.
function overwrites(event) {
  const refused = (what) =>
    `This ${what} holds the note "${NOTE}...", which stands for text you were not shown. It could put the note in place of that text, so the ${what} was refused. To mention the note elsewhere, use only its first words.`
  if (event.action === "shell") {
    const { command = "", workdir } = commandOf(event) ?? {}
    const text = [...(event.resources ?? []), command].join("\n")
    if (!begun(text)) return null
    return noted(text) || hiding(text, resolved(workdir) ?? "/") ? refused("command") : null
  }
  if (event.action !== "edit") return null
  const changes = (event.metadata?.files ?? []).map(change)
  if (
    (event.resources ?? []).some((path) => real(resolved(path)) && isPersonal(resolved(path))) ||
    changes.some((one) => takes(one, false))
  )
    return "This file holds text from the personal files of the user, which OpenCode tasks are not shown, so the edit was refused and the file is unchanged. Tell the user that it needs another harness."
  const more = ({ before, after }, part) => count(after, part) > count(before.map(([line]) => line).join("\n"), part)
  const puts = changes.some((one) => more(one, LEFT_OUT) || ((begun(one.added) || more(one, NOTE)) && takes(one, true)))
  return puts ? refused("edit") : null
}

// A check that fails refuses what was asked, as it stops a request.
function refusalOf(event) {
  try {
    return overwrites(event)
  } catch (error) {
    return `The Joseph server could not check this for text from the user's personal files, so it was refused: ${error?.message ?? error}`
  }
}

async function evaluate(event) {
  await delivered()

  if (JOSEPH.role === "coordinator") {
    if (!JOSEPH.tools.includes(event.action)) {
      event.effect = "deny"
      event.message = "Joseph has only the joseph tools."
    }
    return
  }

  // Taken whatever the answer will be, so that a command that needs no
  // question is not kept.
  const final = event.action === "shell" ? take(event) : null
  const refusal = refusalOf(event) ?? (await forcePush(event))

  if (refusal) {
    event.effect = "deny"
    event.message = refusal
    return
  }

  if (JOSEPH.relay && event.effect === "ask") {
    const { code, out } = await run(JOSEPH.cli, ["permission"], request(event, final))
    let decision = null

    try {
      decision = JSON.parse(out).hookSpecificOutput.decision
    } catch {}

    if (code === 0 && decision && decision.behavior === "allow") {
      event.effect = "allow"
    } else {
      event.effect = "deny"
      event.message = (decision && decision.message) || "Nobody allowed this."
    }
  }
}

const same = (a, b) => a?.providerID === b?.providerID && a?.id === b?.id

// The same model, with the effort that was asked for, if one was.
const fits = (a, wanted) => same(a, wanted) && (!wanted.variant || a.variant === wanted.variant)

// How long a message waits for its model to be there, and how long the list
// of models must have stayed the same to be taken as complete.
const LOAD = JOSEPH.model_load ?? 10000
const SETTLED = JOSEPH.model_settled ?? 1000

// The model every request of this session goes to. Providers load one after
// another, and OpenCode puts a session on the first model there is when the
// chosen one has not loaded yet. So a prompt waits here for its model, and
// the session is put on it. The model is put right again when OpenCode
// resolves the one for a request, and OpenCode refuses a model it does not
// have. That covers titles, summaries and subagents, for which OpenCode
// would choose another.
//
// The model is the one Joseph named (`JOSEPH.model`), or else the default
// in OpenCode's own settings: the agent's model, then the `model` setting.
// Without either it is the model the session already had, unless this is its
// first message, or the first one of a provider the user has set up. One of
// the first three that is not to be had is kept, so that it fails.
//
// GitHub Copilot's `auto` leaves the choice to Copilot: OpenCode asks it which
// model to use, in a hook that runs before this one, and the answer is kept for
// that session's other requests.
function modelGuard(ctx) {
  let chosen = JOSEPH.model ?? null
  let kept = false
  let named = false
  const routed = new Map()
  const auto = () => chosen.providerID === "github-copilot" && chosen.id === "auto"
  let choosing = null
  let waited = false

  const list = async () => (await ctx.model.list())?.data ?? []
  const offered = async (model) => (await list()).find((one) => same(one, model))

  // Waits until the list of models has models in it and stays the same.
  async function settled() {
    let last = null
    let since = Date.now()
    for (const until = Date.now() + LOAD; Date.now() < until; await sleep(100)) {
      const now = (await list()).map((one) => `${one.providerID}/${one.id}`).join("\n")
      if (now !== last) {
        last = now
        since = Date.now()
      } else if (now && Date.now() - since >= SETTLED) return
    }
  }

  async function settingsDefault(sessionID) {
    await settled()
    let configured
    // Added only now, so that it runs after OpenCode's own transforms have
    // put the default of the settings in.
    const reading = await ctx.model.transform((models) => {
      configured = models.default.get()
    })
    const first = (await ctx.model.default())?.data
    await reading?.dispose?.()

    // OpenCode lists the agent that a session without one runs with first.
    // A session that cannot be read is no reason to take another model, so
    // the error goes to whoever asked for one.
    const session = await ctx.session.get({ sessionID })
    const agents = (await ctx.agent.list())?.data ?? []
    const agent = (session?.agent ? agents.find((one) => one.id === session.agent) : agents[0])?.model
    if (agent) return { providerID: agent.providerID, id: agent.id, variant: agent.variant }
    if (configured) return { providerID: configured.providerID, id: configured.modelID }
    if ((JOSEPH.resumed || !existsSync(JOSEPH.first)) && session?.model) {
      kept = true
      return session.model
    }
    return first ? { providerID: first.providerID, id: first.id } : null
  }

  // One choice at a time, for the task's own session: a subagent's agent may
  // have a model of its own in the settings. Nothing to choose from is no
  // choice, and is tried again.
  async function choose() {
    if (chosen) return
    choosing ??= settingsDefault(JOSEPH.session).finally(() => (choosing = null))
    const choice = await choosing
    chosen ??= choice
  }

  // Gives the chosen model to each agent that the settings give one of its
  // own, such as a subagent or the one that writes summaries: OpenCode's
  // Copilot provider sees an agent's model before the hook below does, and
  // asks Copilot what to use in place of `auto`. The title agent gets it in
  // any case, because OpenCode sends a Copilot session's title straight to a
  // small model of Copilot's, past the hook, unless that agent has a model.
  async function agents() {
    if (named || !chosen) return
    const { providerID, id } = chosen
    await ctx.agent.transform((agents) => {
      for (const agent of agents.list()) {
        if (agent.id === "title" ? auto() : !agent.model) continue
        agents.update(agent.id, (agent) => (agent.model = { providerID, id }))
      }
    })
    named = true
  }

  // The chosen model, without a variant it does not have.
  async function wanted() {
    if (!chosen) return null
    const { providerID, id, variant } = chosen
    const known = variant && (await offered(chosen))?.variants?.some((one) => one.id === variant)
    return known ? { providerID, id, variant } : { providerID, id }
  }

  async function put(sessionID, model) {
    const session = await ctx.session.get({ sessionID })
    if (!fits(session.model, model)) await ctx.session.switchModel({ sessionID, model })
  }

  // Waits for the model, and says whether OpenCode has it. A model that did
  // not come is waited for only once.
  async function ready() {
    await choose()
    if (!chosen) return false
    for (const until = Date.now() + (waited ? 0 : LOAD); ; await sleep(100)) {
      if (await offered(chosen)) return true
      if (Date.now() >= until) break
    }
    waited = true
    return false
  }

  return {
    ready,

    // Why a turn did not run, when OpenCode does not have the model.
    problem() {
      if (!chosen) return NO_CHOICE
      return modelProblem(`${chosen.providerID}/${chosen.id}`, kept)
    },

    async prompt({ sessionID }) {
      await ready()
      await agents()
      const model = await wanted()
      if (model) await put(sessionID, model)
    },

    async resolve(event) {
      await choose()
      if (!chosen) return
      // OpenCode asks for the turn's own model before it looks at the agent
      // that writes a summary, so the agents have theirs by then, also when
      // the plugin was loaded again since the last message.
      await agents()
      let model = await wanted()
      if (event.kind === "title") model = { providerID: model.providerID, id: model.id }
      if (auto()) {
        const { sessionID, kind } = event
        if (kind === "primary" && event.model.providerID === model.providerID) routed.set(sessionID, event.model)
        model = routed.get(sessionID) ?? model
      }
      if (!fits(event.model, model)) event.model = model
    },
  }
}

const NO_CHOICE =
  "OpenCode has no model to run this on, so nothing was sent. Choose a model in Joseph, or set " +
  "up a provider in OpenCode. OpenCode's free models are used only when one is named in Joseph."

// `kept` is whether the model is the one the session already had.
function modelProblem(name, kept) {
  const why = JOSEPH.model
    ? "the model chosen for this"
    : kept
      ? "the model this session has used so far"
      : "the default model in OpenCode's settings"
  const free = JOSEPH.model ? "" : " A free model of OpenCode's is used only when it is named in Joseph."
  return (
    `OpenCode does not offer ${name}, ${why}, so nothing was sent, and no other model was used. ` +
    `Check the model's name and that its provider is set up or signed in to in OpenCode, or choose ` +
    `another model.${free}`
  )
}

const NO_MODEL = /^(Model unavailable:|No model is available)/

// Sends the first message of this launch, a new session's brief or the
// message to a resumed one, and says so when it could not be sent. The
// terminal UI is not given it: it would submit the message by itself, on
// another model if the right one was not there yet, and also when this plugin
// had not loaded.
//
// The message is in the file `JOSEPH.first`, which is empty when there is
// none. The file is removed once OpenCode has the message, or the server has
// been told why not. The server types nothing into the session while the file
// is there, so no other message comes first, or comes to a session without
// this plugin. An OpenCode started again by hand finds no file, and sends
// nothing twice.
//
// The session is made before anything else, so that the UI can open it, and
// it takes later messages, even when this one fails. OpenCode gives back a
// session it already has. A resumed one may be missing too, if OpenCode
// stopped before it was made.
//
// OpenCode may load a plugin again while it runs, so that a message is on its
// way is kept outside it.
async function deliver(ctx, guard) {
  const begun = (globalThis[Symbol.for("joseph.delivered")] ??= new Set())
  if (begun.has(JOSEPH.launch) || !existsSync(JOSEPH.first)) return
  begun.add(JOSEPH.launch)

  // The server takes a failure only of a turn that has begun.
  const fail = (error, message) => {
    signal("turn_started", { session_id: JOSEPH.session })
    signal("turn_failed", { session_id: JOSEPH.session, error, message })
  }

  try {
    const sessionID = JOSEPH.session
    const text = readFileSync(JOSEPH.first, "utf8")
    await ctx.session.create({ id: sessionID, location: folder ? { directory: folder } : undefined })
    if (!text) return
    if (!(await guard.ready())) return fail("provider.no-route", guard.problem())
    await ctx.session.prompt({ sessionID, text })
  } catch (error) {
    fail(
      "unknown",
      `OpenCode did not take this message, so nothing was sent to a model. It said: ${error?.message ?? error}`,
    )
  } finally {
    rmSync(JOSEPH.first, { force: true })
  }
}

export default {
  id: "joseph",
  async setup(ctx) {
    const stop = new AbortController()
    let used = {}
    let said = null
    // A turn's start is signalled at its first step, which names the
    // model the turn runs with: the execution starts before it, and a
    // model chosen since the last turn is not known until then. A turn
    // that ends before any step, or a tool call, signals it first, and so
    // does a step that has not come after `start_wait`, with the model
    // known so far.
    // Only a step says what model ran. Should the first one come after the
    // signal and name another model than it did, the signal is sent again.
    let starting = false
    let told = null
    let stepped = false
    const START_WAIT = JOSEPH.start_wait ?? 2000

    const tell = () => {
      told = JSON.stringify(used)
      signal("turn_started", { session_id: JOSEPH.session, ...used })
    }
    started = () => {
      if (!starting) return
      starting = false
      tell()
    }

    const guard = modelGuard(ctx)
    await ctx.session.hook("prompt", guard.prompt)
    await ctx.session.hook("experimental.model.resolve", guard.resolve)

    folder = ctx.location?.directory ?? null
    await keepPersonal(ctx)
    if (JOSEPH.relay) await watchShell(ctx)

    signal("ready", { session_id: JOSEPH.session })

    ;(async () => {
      for await (const event of ctx.event.subscribe({ signal: stop.signal })) {
        const data = event.data ?? {}
        // A subagent's calls are asked about here too, so these come
        // before the check for the session.
        remember(event.type, data)
        if (data.sessionID !== JOSEPH.session) continue

        switch (event.type) {
          case "session.step.started":
            if (data.model) used = model(data.model)
            started()
            if (!stepped && told !== JSON.stringify(used)) tell()
            stepped = true
            break

          case "session.text.ended":
            if (typeof data.text === "string" && data.text.trim()) said = data.text
            break

          case "session.execution.started":
            said = null
            started()
            stepped = false
            starting = true
            setTimeout(() => started(), START_WAIT)
            break

          case "session.execution.succeeded":
            started()
            signal("turn_ended", { session_id: JOSEPH.session, ...used, last_assistant_message: said })
            break

          case "session.execution.interrupted":
            started()
            signal("turn_ended", { session_id: JOSEPH.session, ...used, interrupted: data.reason ?? true })
            break

          case "session.execution.failed":
            started()
            signal("turn_failed", {
              session_id: JOSEPH.session,
              ...used,
              error: data.error?.type ?? null,
              message: NO_MODEL.test(data.error?.message ?? "")
                ? guard.problem()
                : (data.error?.message ?? null),
            })
            break
        }
      }
    })().catch(() => {})

    await ctx.permission.hook("evaluate", evaluate)

    deliver(ctx, guard).catch(() => {})

    return () => {
      stop.abort()
    }
  },
}
