// Loads a plugin written by Joseph.Harness.OpenCode with a stand-in for
// OpenCode's plugin context, and prints what the plugin leaves of the
// `requests` about to be sent, each with the `kind` its hook is named after,
// and of the `skills` OpenCode has found by the time a second message comes,
// from the JSON file named second.
import { readFileSync } from "node:fs"

const [plugin, script] = process.argv.slice(2)
const { requests = [], skills = [] } = JSON.parse(readFileSync(script, "utf8"))

const hooks = {}
const transforms = new Set()

const ctx = {
  event: { subscribe: async function* () {} },
  permission: { hook: () => {} },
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

for (const request of requests) await hooks[request.kind](request)

const offered = new Map(skills.map((skill) => [skill.id, skill]))
await hooks.prompt({})
await hooks.prompt({})
const editor = { list: () => [...offered.values()], remove: (id) => offered.delete(id) }
for (const { fn } of transforms) fn(editor)

console.log(JSON.stringify({ requests, skills: [...offered.keys()], transforms: transforms.size }))
process.exit(0)
