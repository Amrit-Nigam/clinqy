import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import http from "node:http";

const calls = [];
const server = http.createServer(async (request, response) => {
  assert.equal(request.url, "/mcp");
  assert.equal(request.headers.authorization, "Bearer fixture-only");
  if (calls.length) {
    assert.equal(request.headers["mcp-session-id"], "test-session");
    assert.equal(request.headers["mcp-protocol-version"], "2025-06-18");
  }
  if (request.method === "DELETE") {
    calls.push("close");
    response.writeHead(204).end();
    return;
  }
  let raw = "";
  for await (const chunk of request) raw += chunk;
  const { method, id, params } = JSON.parse(raw);
  calls.push(method);
  const reply = result => JSON.stringify({ jsonrpc: "2.0", id, result });
  switch (method) {
    case "initialize":
      response.writeHead(200, { "content-type": "application/json", "mcp-session-id": "test-session" });
      response.end(reply({ protocolVersion: "2025-06-18", capabilities: { tools: {} } }));
      break;
    case "notifications/initialized":
      response.writeHead(202).end();
      break;
    case "tools/list":
      response.writeHead(200, { "content-type": "application/json" });
      response.end(reply({ tools: [{ name: "echo", description: "Echo input", inputSchema: { type: "object" } }] }));
      break;
    case "tools/call": {
      assert.deepEqual(params, { name: "echo", arguments: { text: "Clinqy" } });
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(": heartbeat\r\n\r\n");
      response.end("data: " + reply({ content: [{ type: "text", text: params.arguments.text }] }) + "\r\n\r\n");
      break;
    }
    default: assert.fail("Unexpected method " + method);
  }
});
server.listen(0, "127.0.0.1");
try {
  await once(server, "listening");
  const app = spawn(process.argv[2], ["http://127.0.0.1:" + server.address().port + "/mcp"], { stdio: "inherit", timeout: 15000 });
  const [code] = await once(app, "exit");
  assert.equal(code, 0);
  assert.deepEqual(calls, ["initialize", "notifications/initialized", "tools/list", "tools/call", "close"]);
  console.log("PASS MCP loopback negotiation, real HTTP requests, streamed result and close");
} finally {
  server.close();
  server.closeAllConnections();
}
