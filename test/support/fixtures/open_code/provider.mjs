// Stands in for two model providers, `standin` and `second`, on port 4100,
// and for the internet on port 4101: a proxy that refuses whatever it is
// asked for. Each request is noted, whole, one to a line, in the file named first.
// It runs in a network of its own (see chosen_model_test.exs), so the ports
// are free.
//
// A message with DELEGATE in it is answered by starting a subagent.
import { appendFileSync } from "node:fs"
import { createServer } from "node:http"

const note = (data) => appendFileSync(process.argv[2], JSON.stringify(data) + "\n")

createServer(async (req, res) => {
  let text = ""
  for await (const chunk of req) text += chunk
  const { model, messages = [], tools = [] } = JSON.parse(text || "{}")
  const last = JSON.stringify(messages.at(-1)?.content ?? "")
  note({ model: `${req.url.split("/")[1]}/${model}`, last, request: text })

  const delegate = tools.length && last.includes("DELEGATE")
  const input = { agent: "explore", description: "Look", prompt: "The subagent's work." }
  const call = { name: "subagent", arguments: JSON.stringify(input) }
  const delta = delegate
    ? { role: "assistant", tool_calls: [{ index: 0, id: "call_1", type: "function", function: call }] }
    : { role: "assistant", content: "Done." }
  const chunk = (delta, finish_reason) =>
    `data: ${JSON.stringify({
      id: "x",
      object: "chat.completion.chunk",
      created: 1,
      model,
      choices: [{ index: 0, delta, finish_reason }],
    })}\n\n`

  res.writeHead(200, { "content-type": "text/event-stream" })
  res.end(chunk(delta, null) + chunk({}, delegate ? "tool_calls" : "stop") + "data: [DONE]\n\n")
}).listen(4100, "127.0.0.1")

createServer((req, res) => {
  note({ outside: req.url })
  res.writeHead(502).end()
})
  .on("connect", (req, socket) => {
    note({ outside: req.url })
    socket.on("error", () => {})
    socket.end("HTTP/1.1 502 Refused\r\n\r\n")
  })
  .listen(4101, "127.0.0.1")
