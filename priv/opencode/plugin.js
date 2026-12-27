// Written by the Joseph server for one session (see Joseph.Harness.OpenCode).
// It tells the server where the agent's turns begin and end, and decides
// or passes on the agent's permission questions.
import { spawn } from "node:child_process"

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
// about a shell command names only the commands OpenCode found in it, without what joins them (pipes, conditions, redirections),
// while the call has the command as the agent wrote it. No more than
// CALLS_KEPT are kept, in case the end of one is never told. Some models
// use a call's id again in a later message, so the key names the session
// and the message too: another call's command must never be shown.
const CALLS_KEPT = 200
const calls = new Map()
const callKey = (session, message, id) => JSON.stringify([session, message, id])

function remember(type, data) {
  const key = callKey(data.sessionID, data.assistantMessageID, data.id)

  if (type === "session.tool.called") {
    calls.set(key, data.input)
    if (calls.size > CALLS_KEPT) calls.delete(calls.keys().next().value)
  } else if (type === "session.tool.success" || type === "session.tool.failed") {
    calls.delete(key)
  }
}

// What a permission question is about, as the web app shows it: what the
// tool told OpenCode (such as a description, or the diff of an edit) and
// the resources under their name. A shell command comes whole from its
// call; `partial` says that only its parts were to be had.
function request(event) {
  const resources = event.resources ?? []
  const input = event.metadata && typeof event.metadata === "object" ? { ...event.metadata } : {}
  const key = RESOURCE[event.action] ?? "path"

  if (key === "command") {
    const { type, messageID, id } = event.source ?? {}
    const call = type === "tool" ? calls.get(callKey(event.sessionID, messageID, id)) : null
    if (typeof call?.command === "string" && call.command) {
      return { tool_name: event.action, tool_input: { ...input, ...call } }
    }
    input.command = resources.join("\n")
    return { tool_name: event.action, tool_input: input, partial: true }
  }
  if (resources.length === 1) input[key] = resources[0]
  else input[key === "path" ? "paths" : key] = resources

  return { tool_name: event.action, tool_input: input }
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

async function evaluate(event) {
  await delivered()

  if (JOSEPH.role === "coordinator") {
    if (!JOSEPH.tools.includes(event.action)) {
      event.effect = "deny"
      event.message = "Joseph has only the joseph tools."
    }
    return
  }

  const refusal = await forcePush(event)

  if (refusal) {
    event.effect = "deny"
    event.message = refusal
    return
  }

  if (JOSEPH.relay && event.effect === "ask") {
    const { code, out } = await run(JOSEPH.cli, ["permission"], request(event))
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
