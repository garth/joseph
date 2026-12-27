// Written by the Joseph server for one session (see Joseph.Harness.OpenCode).
// It tells the server where the agent's turns begin and end, and decides
// or passes on the agent's permission questions.
import { spawn } from "node:child_process"
import { resolve } from "node:path"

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
  const refusal = await forcePush(event)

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
    let starting = false
    const START_WAIT = JOSEPH.start_wait ?? 2000

    started = () => {
      if (!starting) return
      starting = false
      signal("turn_started", { session_id: JOSEPH.session, ...used })
    }

    folder = ctx.location?.directory ?? null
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
          case "session.created":
            if (data.model) used = model(data.model)
            break

          case "session.step.started":
            if (data.model) used = model(data.model)
            started()
            break

          case "session.text.ended":
            if (typeof data.text === "string" && data.text.trim()) said = data.text
            break

          case "session.execution.started":
            said = null
            started()
            if (data.model) used = model(data.model)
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
              message: data.error?.message ?? null,
            })
            break
        }
      }
    })().catch(() => {})

    ctx.permission.hook("evaluate", evaluate)

    return () => stop.abort()
  },
}
