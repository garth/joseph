// Loads a plugin written by Joseph.Harness.OpenCode with a stand-in for
// OpenCode's plugin context, and prints what the plugin leaves of the
// `requests` about to be sent, each with the `kind` its hook is named after and
// the files to `write` first, by their paths, and of the `skills` OpenCode has
// found by the time a second message comes, from the JSON file named second. A
// request with `fails` may be stopped by the plugin, and gets the reason there.
// It asks the plugin about each of the `questions` after that. What the plugin
// keeps is in the file named third, for the next run.
import { existsSync, readFileSync, writeFileSync } from "node:fs"

const [plugin, script, store] = process.argv.slice(2)
const { requests = [], skills = [], questions = [] } = JSON.parse(readFileSync(script, "utf8"))

const hooks = {}
const transforms = new Set()

const kept = existsSync(store) ? JSON.parse(readFileSync(store, "utf8")) : {}
const ctx = {
  event: { subscribe: async function* () {} },
  permission: { hook: (name, fn) => (hooks[name] = fn) },
  storage: {
    get: async (key) => kept[key],
    set: async (key, value) => writeFileSync(store, JSON.stringify({ ...kept, [key]: value })),
  },
  session: { hook: async (name, fn) => (hooks[name] = fn) },
  skill: {
    transform: async (fn) => {
      const entry = { fn }
      transforms.add(entry)
      return { dispose: async () => transforms.delete(entry) }
    },
  },
}

const { default: definition } = await import(plugin)
await definition.setup(ctx)

for (const request of requests) {
  for (const [path, text] of Object.entries(request.write ?? {})) writeFileSync(path, text)
  const sent = hooks[request.kind](request)
  if (request.fails) request.fails = await sent.then(() => "It was sent.", (error) => error.message)
  else await sent
}

const offered = new Map(skills.map((skill) => [skill.id, skill]))
await hooks.prompt({})
await hooks.prompt({})
const editor = { list: () => [...offered.values()], remove: (id) => offered.delete(id) }
for (const { fn } of transforms) fn(editor)

for (const question of questions) await hooks.evaluate(question)

console.log(JSON.stringify({ requests, questions, skills: [...offered.keys()], transforms: transforms.size }))
process.exit(0)
