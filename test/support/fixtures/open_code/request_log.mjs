// A stand-in for a model provider that writes down every request it is
// sent, whole, one to a line, in the file named first. It answers "Done.",
// except that a message with `READ <path>` in it is first answered with a
// call of the `read` tool for that path, one with `WRITE <path>` with a call of
// the `write` tool that puts there what a tool last gave it, and a request for a
// summary gets one in the form OpenCode asks for. Anything asked of the proxy on
// port 4101 is refused and written down as `outside`.
import { appendFileSync } from "node:fs"
import { createServer } from "node:http"

const [log] = process.argv.slice(2)
const note = (entry) => appendFileSync(log, JSON.stringify(entry) + "\n")

function chunk(delta, finish) {
  const choice = { index: 0, delta: { role: "assistant", ...delta }, finish_reason: finish }
  return `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "m", choices: [choice] })}\n\n`
}

const SUMMARY = ["Objective", "Requirements", "Decisions", "Work State", "Next Move", "Relevant Files", "Important Context"]
  .map((name) => `## ${name}\n- (none)`)
  .join("\n\n")

function answer(body) {
  const { messages = [], tools = [] } = JSON.parse(body)
  const last = messages.at(-1)
  if (JSON.stringify(last?.content ?? "").includes("## Next Move")) return chunk({ content: SUMMARY }, "stop")
  const [, name, path] = (last?.role === "user" && JSON.stringify(last.content).match(/(READ|WRITE) ([\w./-]+)/)) || []
  const tool = name?.toLowerCase()
  if (!tools.some(({ function: known }) => known?.name === tool)) return chunk({ content: "Done." }, "stop")
  // What it writes is the last thing a tool gave it, as an agent would that
  // changes a file it has read.
  const content = messages.findLast(({ role }) => role === "tool")?.content
  const call = { name: tool, arguments: JSON.stringify(tool === "write" ? { path, content } : { path }) }
  return chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: call }] }, "tool_calls")
}

createServer((request, response) => {
  let body = ""
  request.on("data", (part) => (body += part))
  request.on("end", () => {
    if (request.method === "POST") note({ request: body })
    response.writeHead(200, { "content-type": "text/event-stream" })
    response.end((request.method === "POST" ? answer(body) : "") + "data: [DONE]\n\n")
  })
}).listen(4100, "127.0.0.1")

const proxy = createServer((request, response) => {
  note({ outside: request.url })
  response.writeHead(403).end()
})
proxy.on("connect", (request, socket) => {
  note({ outside: request.url })
  socket.end("HTTP/1.1 403 Forbidden\r\n\r\n")
})
proxy.listen(4101, "127.0.0.1")
