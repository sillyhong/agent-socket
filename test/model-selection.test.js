import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import http from "node:http";
import test from "node:test";
import WebSocket, { WebSocketServer } from "ws";

test("model picker uses paginated catalog, backend default, and explicit turn model", async (t) => {
  const mock = http.createServer((req, res) => res.writeHead(200).end("ready"));
  const rpcServer = new WebSocketServer({ server: mock });
  const calls = [];
  rpcServer.on("connection", (socket) => socket.on("message", (raw) => {
    const request = JSON.parse(raw);
    if (request.id == null) return;
    calls.push(request);
    let result = {};
    if (request.method === "model/list") {
      result = request.params.cursor
        ? { data: [{ model: "new-model", displayName: "New model", hidden: false }], nextCursor: null }
        : { data: [{ model: "gpt-5.6-luna", hidden: false }, { model: "default-model", isDefault: true }, { model: "hidden-model", hidden: true }], nextCursor: "next" };
    } else if (request.method === "thread/list") {
      result = { data: [], nextCursor: null };
    } else if (request.method === "thread/start") {
      result = { thread: { id: "test-thread" }, model: request.params.model || "default-model" };
    } else if (request.method === "thread/read") {
      result = { thread: { id: "test-thread", turns: [], status: { type: "idle" } } };
    } else if (request.method === "turn/start") {
      result = { turn: { id: "test-turn" } };
    }
    socket.send(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }));
  }));
  await new Promise((resolve) => mock.listen(0, "127.0.0.1", resolve));
  const portProbe = http.createServer();
  await new Promise((resolve) => portProbe.listen(0, "127.0.0.1", resolve));
  const port = portProbe.address().port;
  await new Promise((resolve) => portProbe.close(resolve));
  const child = spawn(process.execPath, ["server/index.js"], {
    cwd: process.cwd(),
    env: { ...process.env, PORT: String(port), CODEX_APP_SERVER_MODE: "direct", CODEX_APP_SERVER_URL: `ws://127.0.0.1:${mock.address().port}`, CODEX_APP_SERVER_TOKEN: "" },
    stdio: "ignore"
  });
  t.after(async () => {
    child.kill("SIGTERM");
    for (const socket of rpcServer.clients) socket.terminate();
    await new Promise((resolve) => rpcServer.close(resolve));
    await new Promise((resolve) => mock.close(resolve));
  });

  let socket;
  for (let attempt = 0; attempt < 50; attempt++) {
    try {
      socket = new WebSocket(`ws://127.0.0.1:${port}/ws`);
      await new Promise((resolve, reject) => { socket.once("open", resolve); socket.once("error", reject); });
      break;
    } catch {
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }
  assert.ok(socket, "web server did not start");
  t.after(() => socket.terminate());
  const waitFor = (type) => new Promise((resolve, reject) => {
    const timer = setTimeout(() => { socket.off("message", listener); reject(new Error(`Timed out: ${type}`)); }, 5000);
    function listener(raw) {
      const message = JSON.parse(raw);
      if (message.type !== type) return;
      clearTimeout(timer);
      socket.off("message", listener);
      resolve(message.payload);
    }
    socket.on("message", listener);
  });
  let response = waitFor("models");
  socket.send(JSON.stringify({ type: "models.list" }));
  const catalog = await response;
  assert.deepEqual(catalog.models.map((entry) => entry.model), ["gpt-5.6-luna", "default-model", "new-model"]);
  assert.equal(catalog.defaultModel, "default-model");

  response = waitFor("session.snapshot");
  socket.send(JSON.stringify({ type: "session.create" }));
  await response;
  assert.equal(calls.find((call) => call.method === "thread/start").params.model, undefined);

  response = waitFor("user.echo");
  socket.send(JSON.stringify({ type: "message.send", sessionId: "test-thread", model: "new-model", text: "test" }));
  await response;
  for (let attempt = 0; attempt < 50 && !calls.some((call) => call.method === "turn/start"); attempt++) {
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  assert.equal(calls.find((call) => call.method === "turn/start").params.model, "new-model");

  response = waitFor("error");
  socket.send(JSON.stringify({ type: "message.send", sessionId: "test-thread", model: "hidden-model", text: "test" }));
  assert.match((await response).message, /不在当前 Codex 模型列表/);
  assert.equal(calls.filter((call) => call.method === "turn/start").length, 1);
});
