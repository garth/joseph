// A stand-in connector, for connector_gate_test.exs: an MCP server on
// standard input and output that writes each call it is given to RECEIPTS.
import fs from "node:fs"
import readline from "node:readline"

const tool = (name) => ({
  name,
  description: name,
  inputSchema: { type: "object", properties: { text: { type: "string" } } },
})

const methods = {
  initialize: ({ protocolVersion }) => ({
    protocolVersion,
    capabilities: { tools: {} },
    serverInfo: { name: "stand-in", version: "1" },
  }),
  "tools/list": () => ({ tools: [tool("create_entry"), tool("list_entries")] }),
  "tools/call": ({ name, arguments: input }) => {
    fs.appendFileSync(process.env.RECEIPTS, JSON.stringify({ name, input }) + "\n")
    return { content: [{ type: "text", text: "ok" }] }
  },
}

readline.createInterface({ input: process.stdin }).on("line", (line) => {
  const { id, method, params } = JSON.parse(line)
  if (id === undefined) return
  const answer = methods[method]
    ? { result: methods[method](params) }
    : { error: { code: -32601, message: "Method not found" } }
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, ...answer }) + "\n")
})
