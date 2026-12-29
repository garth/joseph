// Loads a plugin written by Joseph.Harness.OpenCode with a stand-in for
// OpenCode's plugin context, feeds it the events and permission questions
// in the JSON file named second, and prints what its hook decided. Each
// decision is also noted, after the calls the stand-in records, in `calls`
// beside the plugin. `shells` are the shell commands about to run, each
// with the `session` that OpenCode names once every plugin has seen it and
// the `change` a later plugin made to it. `requests` are the requests about
// to be sent, each with the `kind` its hook is named after, and `skills` the
// ones OpenCode has found when a second message comes: what the plugin leaves
// of both is written to `screened`, beside the plugin.
import { appendFileSync, readFileSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"

const [plugin, script] = process.argv.slice(2)
const { events, questions, shells = [], requests = [], skills = [], directory } = JSON.parse(readFileSync(script, "utf8"))

const queue = []
let waiting = null
const hooks = {}
const session = {}
const transforms = new Set()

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
  shell: { hook: (name, fn) => (hooks[name] = fn) },
  session: { hook: async (name, fn) => (session[name] = fn) },
  skill: {
    transform: async (fn) => {
      const entry = { fn }
      transforms.add(entry)
      return { dispose: async () => transforms.delete(entry) }
    },
  },
  location: directory && { directory },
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

for (const request of requests) await session[request.kind](request)
const offered = new Map(skills.map((skill) => [skill.id, skill]))
if (skills.length) {
  await session.prompt({})
  await session.prompt({})
  const editor = { list: () => [...offered.values()], remove: (id) => offered.delete(id) }
  for (const { fn } of transforms) fn(editor)
}
const left = { requests, skills: [...offered.keys()], transforms: transforms.size }
writeFileSync(join(dirname(plugin), "screened"), JSON.stringify(left))

// Let the signals in flight finish.
await new Promise((r) => setTimeout(r, 1500))
console.log(JSON.stringify(decided))
process.exit(0)
