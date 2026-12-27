// A stand-in for the Messages API, for connector_gate_test.exs. It asks for
// the tool call in CALL once and ends the turn when it has the result. It
// writes its port to PORT_FILE, and each tool result it is given to RESULTS.
import fs from "node:fs"
import http from "node:http"

const call = JSON.parse(process.env.CALL)

function message(request) {
  const last = request.messages?.at(-1)?.content
  const results = Array.isArray(last) ? last.filter((block) => block.type === "tool_result") : []
  for (const result of results) fs.appendFileSync(process.env.RESULTS, JSON.stringify(result) + "\n")

  const offered = (request.tools ?? []).some((tool) => tool.name === call.name)
  const ask = offered && results.length === 0

  return {
    id: `msg_${Date.now()}`,
    type: "message",
    role: "assistant",
    model: request.model,
    content: ask
      ? [{ type: "tool_use", id: `toolu_${Date.now()}`, name: call.name, input: call.input }]
      : [{ type: "text", text: "Done." }],
    stop_reason: ask ? "tool_use" : "end_turn",
    stop_sequence: null,
    usage: { input_tokens: 10, output_tokens: 5 },
  }
}

function stream(response, reply) {
  const send = (type, data) =>
    response.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`)

  response.setHeader("content-type", "text/event-stream")
  send("message_start", { message: { ...reply, content: [], stop_reason: null } })

  reply.content.forEach((block, index) => {
    const text = block.type === "text"
    send("content_block_start", {
      index,
      content_block: text ? { ...block, text: "" } : { ...block, input: {} },
    })
    send("content_block_delta", {
      index,
      delta: text
        ? { type: "text_delta", text: block.text }
        : { type: "input_json_delta", partial_json: JSON.stringify(block.input) },
    })
    send("content_block_stop", { index })
  })

  send("message_delta", {
    delta: { stop_reason: reply.stop_reason, stop_sequence: null },
    usage: { output_tokens: 5 },
  })
  send("message_stop", {})
  response.end()
}

const server = http.createServer((request, response) => {
  let body = ""
  request.on("data", (chunk) => (body += chunk))
  request.on("end", () => {
    if (!request.url.startsWith("/v1/messages") || request.url.includes("count_tokens")) {
      response.setHeader("content-type", "application/json")
      response.end(JSON.stringify({ input_tokens: 10 }))
      return
    }

    const parsed = JSON.parse(body)
    const reply = message(parsed)
    if (parsed.stream) return stream(response, reply)
    response.setHeader("content-type", "application/json")
    response.end(JSON.stringify(reply))
  })
})

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(process.env.PORT_FILE + ".part", String(server.address().port))
  fs.renameSync(process.env.PORT_FILE + ".part", process.env.PORT_FILE)
})

// The test ends this by closing its standard input.
process.stdin.on("end", () => process.exit(0)).resume()
