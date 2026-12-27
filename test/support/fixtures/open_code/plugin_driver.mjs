// Loads a plugin written by Joseph.Harness.OpenCode with a stand-in for
// OpenCode's plugin context, feeds it the events and permission questions
// in the JSON file named second, and prints what its hook decided. Each
// decision is also noted, after the calls the stand-in records, in `calls`
// beside the plugin. `shells` are the shell commands about to run, each
// with the `session` that OpenCode names once every plugin has seen it and
// the `change` a later plugin made to it.
import { appendFileSync, readFileSync } from "node:fs"
import { dirname, join } from "node:path"

const [plugin, script] = process.argv.slice(2)
const { events, questions, shells = [], directory } = JSON.parse(readFileSync(script, "utf8"))

const queue = []
let waiting = null
const hooks = {}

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

// Let the signals in flight finish.
await new Promise((r) => setTimeout(r, 1500))
console.log(JSON.stringify(decided))
process.exit(0)
