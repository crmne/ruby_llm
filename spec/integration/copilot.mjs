// Run with node spec/integration/copilot.mjs after installing the optional SDK.
// Exercise the real SDK with a local streaming endpoint and no GitHub account.
import assert from "node:assert/strict"
import { once } from "node:events"
import http from "node:http"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { CopilotClient, RuntimeConnection } from "@microsoft/copilot-sdk"
import { step } from "../../lib/ruby_llm/providers/copilot/step.mjs"

const home = mkdtempSync(join(tmpdir(), "copilot-spec-"))
let withTool = false
const server = http.createServer(async (req, res) => {
  let raw = ""
  for await (const chunk of req) raw += chunk
  const body = JSON.parse(raw)
  assert.deepEqual(body.tools?.map(tool => tool.function.name) ?? [], withTool ? ["ruby_llm_0"] : [])
  res.writeHead(200, { "Content-Type": "text/event-stream" })
  const tool_calls = [{
    index: 0, id: "call_0", type: "function",
    function: { name: "ruby_llm_0", arguments: '{"city":"Berlin"}' }
  }]
  const delta = withTool ? { role: "assistant", tool_calls } : { role: "assistant", content: "Hello" }
  const chunks = [{ delta, finish_reason: null }, { delta: {}, finish_reason: withTool ? "tool_calls" : "stop" }]
  if (withTool) chunks.unshift({ delta: { role: "assistant", content: "Checking." }, finish_reason: null })
  for (const choice of chunks) {
    const data = { id: "c", model: "test", object: "chat.completion.chunk", choices: [{ ...choice, index: 0 }] }
    res.write("data: " + JSON.stringify(data) + "\n\n")
  }
  res.end("data: [DONE]\n\n")
})

class LocalClient extends CopilotClient {
  constructor({ github, ...config }) {
    assert.deepEqual(github, { token: "synthetic", useLoggedInUser: false })
    super({ ...config, runtime: RuntimeConnection.forDefault({ baseDirectory: home }) })
  }

  createSession(config) {
    const baseUrl = "http://127.0.0.1:" + server.address().port
    return super.createSession({
      ...config, workingDirectory: home, model: "local/chat", github: { capi: { enabled: false } },
      inference: {
        ...config.inference,
        providers: [{ name: "local", type: "openai", baseUrl, apiKey: "synthetic", wireApi: "completions" }],
        models: [{ provider: "local", id: "chat", modelId: "gpt-4.1" }]
      }
    })
  }
}

try {
  server.listen(0, "127.0.0.1")
  await once(server, "listening")
  const input = { token: "synthetic", transcript: "hello", instructions: "hello", model: "test", stream: true }
  const events = []
  await step({ ...input, tools: [] }, event => events.push(event), LocalClient)
  assert.deepEqual(events, [{ delta: "Hello" }, { text: "Hello" }])
  withTool = true
  const tools = [{ name: "weather", description: "weather", input_schema: { type: "object", properties: { city: { type: "string" } } } }]
  const calls = []
  await step({ ...input, tools }, event => calls.push(event), LocalClient)
  assert.deepEqual(calls, [{ delta: "Checking." }, { call: "weather", arguments: { city: "Berlin" } }])
} finally {
  server.close()
  rmSync(home, { recursive: true, force: true })
}
