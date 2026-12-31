// Loads a plugin written by Joseph.Harness.OpenCode with a stand-in for
// OpenCode's plugin context, feeds it the events and permission questions
// in the JSON file named second, and prints what its hook decided. Each
// decision is also noted, after the calls the stand-in records, in `calls`
// beside the plugin. `shells` are the shell commands about to run, each
// with the `session` that OpenCode names once every plugin has seen it and
// the `change` a later plugin made to it.
//
// `opencode` is what the stand-in has, all of it optional:
//   lists    the lists of models, each with the time (`after`, in ms) from
//            which OpenCode gives it
//   default  the model OpenCode takes when nothing names one
//   setting  the `model` of OpenCode's own settings
//   agents   OpenCode's agents, the one a session runs with by default first
//   sessions the sessions OpenCode has, by ID
//   unread   what OpenCode says the first time it is asked for a session, which it
//            then cannot read
//   refuses  what OpenCode says to a prompt sent to it
//   unlisted what OpenCode says when it cannot list its models
//   reload   whether OpenCode loads the plugin a second time
// `prompts` are the sessions a message is submitted to, and `resolves` the
// models OpenCode is about to use. `skills` are those OpenCode has found by
// the time the messages have come, and `requests` the requests it is about to
// send, each with the `kind` its hook is named after. What the plugin does
// about them, and what it leaves of them, is noted in `calls` as well.
import { appendFileSync, readFileSync } from "node:fs"
import { dirname, join } from "node:path"

const [plugin, script] = process.argv.slice(2)
const {
  events = [],
  questions = [],
  shells = [],
  prompts = [],
  resolves = [],
  skills = [],
  requests = [],
  opencode = {},
  directory,
} = JSON.parse(readFileSync(script, "utf8"))

const began = Date.now()
const note = (what, data) =>
  appendFileSync(join(dirname(plugin), "calls"), `${what} ${JSON.stringify(data)}\n`)
const models = () =>
  (opencode.lists ?? []).filter(({ after = 0 }) => Date.now() - began >= after).at(-1)?.models ?? []
const sessions = opencode.sessions ?? {}

const queue = []
let waiting = null
const hooks = {}
const transforms = new Set()

// Every hook registered under a name runs, in the order they came.
function sessionHook(name, fn) {
  const earlier = hooks[name]
  hooks[name] = earlier
    ? async (event) => {
        await earlier(event)
        await fn(event)
      }
    : fn
}

const ctx = {
  event: {
    subscribe: () => ({
      [Symbol.asyncIterator]: () => ({
        next: () =>
          new Promise((resolve) => {
            if (queue.length) resolve({ value: queue.shift(), done: false })
            else waiting = resolve
          }),
      }),
    }),
  },
  permission: { hook: (name, fn) => (hooks[name] = fn) },
  storage: { get: async () => undefined, set: async () => {} },
  shell: { hook: (name, fn) => (hooks[name] = fn) },
  location: directory && { directory },
  session: {
    hook: sessionHook,
    get: async ({ sessionID }) => {
      const { unread } = opencode
      delete opencode.unread
      if (unread) throw new Error(unread)
      if (!sessions[sessionID]) throw new Error("Session not found")
      return { ...sessions[sessionID] }
    },
    // OpenCode gives back a session it has.
    create: async ({ id }) => {
      if (sessions[id]) return
      sessions[id] = {}
      note("created", id)
    },
    switchModel: async ({ sessionID, model }) => {
      sessions[sessionID].model = model
      note("switched", { sessionID, model })
    },
    prompt: async ({ sessionID, text }) => {
      if (opencode.refuses) throw new Error(opencode.refuses)
      await hooks.prompt({ sessionID })
      note("prompt", { sessionID, text, model: sessions[sessionID].model })
    },
  },
  skill: {
    transform: async (change) => {
      const entry = { change }
      transforms.add(entry)
      return { dispose: async () => transforms.delete(entry) }
    },
  },
  model: {
    list: async () => {
      if (opencode.unlisted) throw new Error(opencode.unlisted)
      return { data: models() }
    },
    default: async () => ({ data: opencode.default ?? models()[0] }),
    transform: async (change) => {
      change({ default: { get: () => opencode.setting } })
      return { dispose: async () => {} }
    },
  },
  agent: {
    list: async () => ({ data: opencode.agents ?? [] }),
    transform: async (change) =>
      change({
        list: () => (opencode.agents ?? []).map((agent) => ({ ...agent })),
        update: (id, update) => {
          const agent = {}
          update(agent)
          note("agent", { id, ...agent })
        },
      }),
  },
}

function emit(event) {
  if (waiting) {
    const resolve = waiting
    waiting = null
    resolve({ value: event, done: false })
  } else queue.push(event)
}

const { default: definition } = await import(plugin)
await definition.setup(ctx)
if (opencode.reload) await definition.setup(ctx)

for (const sessionID of prompts) {
  await hooks.prompt({ sessionID })
  note("submitted", { sessionID, model: sessions[sessionID]?.model })
}

for (const event of resolves) {
  await hooks["experimental.model.resolve"](event)
  note("resolved", event)
}

if (skills.length) {
  const offered = new Map(skills.map((skill) => [skill.id, skill]))
  const editor = { list: () => [...offered.values()], remove: (id) => offered.delete(id) }
  for (const { change } of transforms) change(editor)
  note("offered", [...offered.keys()])
}

for (const request of requests) {
  await hooks[request.kind](request)
  note("sent", request)
}

for (const event of events) {
  emit(event)
  await new Promise((r) => setTimeout(r, 20))
}

for (const { command, cwd, session, change } of shells) {
  const invocation = { command, cwd, timeout: 0, shell: "/bin/sh", env: {} }
  hooks["create.before"]?.(invocation)
  Object.assign(invocation, change)
  invocation.env.OPENCODE_SESSION_ID = session
}

const decided = []
for (const question of questions) {
  const event = { ...question }
  await hooks.evaluate(event)
  appendFileSync(join(dirname(plugin), "calls"), `decided ${event.action}\n`)
  decided.push({ effect: event.effect, message: event.message ?? null })
}

// Let the signals in flight finish.
await new Promise((r) => setTimeout(r, 1500))
console.log(JSON.stringify(decided))
process.exit(0)
