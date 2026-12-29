// Written by the Joseph server for one session (see Joseph.Harness.OpenCode).
// It tells the server where the agent's turns begin and end, and decides
// or passes on the agent's permission questions. It also keeps every request
// of the session, and of its subagents, on the one model it was given.
import { spawn } from "node:child_process"
import { existsSync, readFileSync, realpathSync, rmSync } from "node:fs"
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

// The user's personal Claude Code files (`JOSEPH.personal`, files and
// folders), which no request may hold. OpenCode is told not to read them, but
// a setting or a link can still lead it to one. A link can change while the
// session runs, so each is followed again at every look, and what it led to
// before is remembered.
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

const LEFT_OUT = "(The Joseph server left out one of the user's personal files here.)"

// OpenCode puts the name of the file before each file's instructions, and
// this takes out what follows the name of a personal one: up to the next name,
// or to the end of the text. A change to a file is told as a diff in a block.
const SECTION =
  /(?<=^|\n\n|\n?New instructions apply from:\n|\n?The instructions changed:\n)(?=Instructions from: \/|The instructions from \/|New instructions apply from:\n|The instructions changed:\n)/

function without(text) {
  if (typeof text !== "string" || !/nstructions from:? \//.test(text)) return text
  return text
    .split(SECTION)
    .map((section) => {
      const file = section.match(/^Instructions from: (\/[^\n]*)/)
      if (file) {
        if (!isPersonal(file[1])) return section
        return LEFT_OUT + (section.endsWith("\n\n") ? "\n\n" : "")
      }

      const diff = section.match(/^The instructions from (\/[^\n]*) changed\. Here's the diff:\n```diff\n/)
      if (!diff || !isPersonal(diff[1])) return section
      const end = section.slice(diff[0].length).match(/(?:^|\n)```(?=\n|$)/)
      return LEFT_OUT + (end ? section.slice(diff[0].length + end.index + end[0].length) : "")
    })
    .join("")
}

// Takes the personal files out of a request, as the last thing before
// OpenCode sends it. The instructions are one text made of several, which
// OpenCode also gives one by one: cutting those first leaves alone the ones
// that come after.
function screen(event) {
  const cuts = []
  for (const part of event.system ?? []) {
    for (const { text } of part.metadata?.experimental?.instructions ?? []) {
      const kept = without(text)
      if (kept !== text) cuts.push([text, kept])
    }
  }

  const clean = (text) => without(cuts.reduce((rest, [cut, kept]) => rest.split(cut).join(kept), text))
  const cleaned = (part) => (typeof part?.text === "string" ? { ...part, text: clean(part.text) } : part)

  event.system = (event.system ?? []).map(cleaned)
  // What the agent itself read or wrote is not touched, only what OpenCode
  // added: news of changed instructions, and a subfolder's AGENTS.md.
  event.messages = (event.messages ?? []).map((message) => {
    if (message.role !== "system" && !message.metadata?.instruction) return message
    if (typeof message.content === "string") return { ...message, content: clean(message.content) }
    return { ...message, content: message.content.map(cleaned) }
  })
  // A provider that takes the instructions apart from the messages may have
  // its own copy of them here.
  for (const [name, value] of Object.entries(event.options ?? {})) {
    if (typeof value === "string") event.options[name] = clean(value)
  }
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
  for (const skill of [...skills.list()]) {
    let keep = false
    try {
      keep = kept(skill)
    } catch {}
    if (!keep) skills.remove(skill.id)
  }
}

async function keepPersonal(ctx) {
  for (const name of ["context", "compaction", "generate", "title"]) await ctx.session?.hook(name, screen)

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
