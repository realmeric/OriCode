// A call that waits on the user's Allow (K-404), through the real engine with the wait shortened:
// a stand-in Codex in the thread's place, the test calling the tools over MCP as its agent would
// and answering the app's events and the user's ask as the app would.
import { chmod, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import { notAnswered } from "../asking.ts";
import { engineWith, sandbox } from "./engine.ts";

const wait = 1500;

async function call(url: string, name: string, args: object = {}): Promise<any> {
  const response = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json", accept: "application/json, text/event-stream" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } }),
  });
  const { result } = await response.json();
  const text = result.content.at(-1).text;
  return result.isError ? { error: text } : JSON.parse(text);
}

/// An engine whose calls wait `wait` ms for the user, and a thread on it with the Mac's tools.
async function thread(t: { after: (fn: () => unknown) => void }, threadId: string) {
  const { bin, env } = await sandbox();
  const log = join(await mkdtemp(join(tmpdir(), "oricode-asking-logs-")), "codex.log");
  const standIn = new URL("./fixtures/codex-app-server.ts", import.meta.url).pathname;
  await writeFile(join(bin, "codex"), `#!/bin/sh\nexport CODEX_LOG='${log}'\ncase "$*" in\n  --version) echo "codex-cli 9.9.9" ;;\n  *) exec "${process.execPath}" "${standIn}" "$@" ;;\nesac\n`);
  await chmod(join(bin, "codex"), 0o755);
  const cwd = await mkdtemp(join(tmpdir(), "oricode-asking-"));
  const engine = engineWith({ ...env, ORICODE_ANSWER_WAIT: String(wait) });
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const from = engine.lines.length;
  await engine.request("send", { threadId, cwd, text: "hello", permissionMode: "default", provider: "codex", mac: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === threadId, from);
  const started = (await readFile(log, "utf8"))
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line))
    .find((message) => message.method === "thread/start");
  const url: string = started.params.config["mcp_servers.oricode"].url;
  /// The app's answer to the next `name` event after `from`.
  const reply = async (name: string, from: number, result: unknown) => {
    const asked = await engine.until((line) => line.event === name, from);
    await engine.request("app.reply", { requestId: asked.requestId, result });
    return asked;
  };
  return { engine, url, reply, cwd };
}

const molten = { name: "OriCode Molten", bundleId: "com.realmeric.oricode.molten" };
const looser = "Set this thread's permission mode to Don't ask";
const changeArgs = { permission_mode: "bypassPermissions", reason: "To run the build unasked." };

test("a first look at an app answers after the wait with its card up, the same call again answers at once, and a late Allow lets the thread in then", async (t) => {
  const { engine, url, reply } = await thread(t, "late-allow");
  let from = engine.lines.length;
  const began = Date.now();
  const first = call(url, "screenshot", { app: "molten" });
  await reply("mac.find", from, molten);
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.deepEqual(await first, notAnswered("to let this thread see and use OriCode Molten"));
  assert.ok(Date.now() - began >= wait - 50);
  // Time passing allowed nothing: no picture was taken and the card is still up.
  assert.equal(engine.lines.slice(from).some((line) => ["mac.screenshot", "ask.cancelled", "ask.heard"].includes(line.event)), false);

  from = engine.lines.length;
  const again = call(url, "click", { app: "molten", x: 1, y: 2 });
  await reply("mac.find", from, molten);
  assert.deepEqual(await again, notAnswered("to let this thread see and use OriCode Molten"));
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask" || line.event === "mac.click"), false);

  from = engine.lines.length;
  await engine.request("answer", { requestId: asked.requestId, allow: true, optionId: "allow" });
  const heard = await engine.until((line) => line.event === "ask.heard", from);
  assert.deepEqual(heard, { event: "ask.heard", threadId: "late-allow", requestId: asked.requestId, text: "[OriCode] The user let you see and use OriCode Molten now, which you asked earlier." });

  from = engine.lines.length;
  const picture = call(url, "screenshot", { app: "molten" });
  await reply("mac.find", from, molten);
  await reply("mac.screenshot", from, { image: "aGk=", mimeType: "image/jpeg", window: "Molten" });
  assert.deepEqual(await picture, { window: "Molten" });
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask"), false);
});

test("a late Deny on an app is told to the thread and lets nothing in", async (t) => {
  const { engine, url, reply } = await thread(t, "late-deny");
  let from = engine.lines.length;
  const first = call(url, "type_text", { app: "molten", text: "hi" });
  await reply("mac.find", from, molten);
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.equal((await first).answered, false);

  from = engine.lines.length;
  await engine.request("answer", { requestId: asked.requestId, allow: false, optionId: "deny" });
  const heard = await engine.until((line) => line.event === "ask.heard", from);
  assert.equal(heard.text, "[OriCode] The user didn't let you see and use OriCode Molten, which you asked earlier. Don't ask again unless they tell you to.");
  assert.equal(engine.lines.slice(from).some((line) => line.event === "mac.type"), false);

  // Still not allowed: the next call asks again.
  from = engine.lines.length;
  const next = call(url, "type_text", { app: "molten", text: "hi" });
  await reply("mac.find", from, molten);
  await engine.until((line) => line.event === "ask", from);
  assert.equal((await next).answered, false);
  assert.equal(engine.lines.slice(from).some((line) => line.event === "mac.type"), false);
});

test("a looser mode answers after the wait, the same call again answers at once, and a late Allow makes the change then and says so", async (t) => {
  const { engine, url, reply } = await thread(t, "menu-allow");
  let from = engine.lines.length;
  const first = call(url, "change_thread", changeArgs);
  await reply("oricode.act", from, { change: looser });
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.equal(asked.tool, "OriCode");
  assert.deepEqual(await first, notAnswered(`to allow this: ${looser}`));
  assert.equal(engine.lines.slice(from).some((line) => line.event === "oricode.act" && line.allowed), false);

  from = engine.lines.length;
  const again = call(url, "change_thread", changeArgs);
  await reply("oricode.act", from, { change: looser });
  assert.deepEqual(await again, notAnswered(`to allow this: ${looser}`));
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask"), false);

  from = engine.lines.length;
  await engine.request("answer", { requestId: asked.requestId, allow: true, optionId: "allow" });
  const made = await engine.until((line) => line.event === "oricode.act", from);
  assert.deepEqual([made.tool, made.allowed, made.args], ["change_thread", true, changeArgs]);
  await engine.request("app.reply", { requestId: made.requestId, result: { permissionMode: "bypassPermissions" } });
  const heard = await engine.until((line) => line.event === "ask.heard", from);
  assert.equal(heard.text, `[OriCode] The user allowed what you asked earlier, and it's done: ${looser}.\n${JSON.stringify({ permissionMode: "bypassPermissions" }, null, 2)}`);
});

test("a late Deny on a change makes none and is told; an answer in time is the call's own, as before", async (t) => {
  const { engine, url, reply } = await thread(t, "menu-deny");
  let from = engine.lines.length;
  const first = call(url, "run_command", { command: "make run", reason: "To watch it start." });
  await reply("oricode.act", from, { change: "Run make run in a terminal block in this thread" });
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.equal((await first).answered, false);
  from = engine.lines.length;
  await engine.request("answer", { requestId: asked.requestId, allow: false, optionId: "deny" });
  const heard = await engine.until((line) => line.event === "ask.heard", from);
  assert.equal(heard.text, "[OriCode] The user didn't allow what you asked earlier: Run make run in a terminal block in this thread. Don't ask again unless they tell you to.");
  assert.equal(engine.lines.slice(from).some((line) => line.event === "oricode.act"), false);

  from = engine.lines.length;
  const inTime = call(url, "change_thread", changeArgs);
  await reply("oricode.act", from, { change: looser });
  const now = await engine.until((line) => line.event === "ask", from);
  await engine.request("answer", { requestId: now.requestId, allow: true, optionId: "allow" });
  await reply("oricode.act", engine.lines.indexOf(now), { permissionMode: "bypassPermissions" });
  assert.deepEqual(await inTime, { permissionMode: "bypassPermissions" });
  await new Promise((done) => setTimeout(done, wait + 200));
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask.heard"), false);
});

test("closing the thread takes a card up after its call away, and nothing it asked is done", async (t) => {
  const { engine, url, reply } = await thread(t, "closed");
  const from = engine.lines.length;
  const first = call(url, "screenshot", { app: "molten" });
  await reply("mac.find", from, molten);
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.equal((await first).answered, false);
  await engine.request("close", { threadId: "closed" });
  assert.equal((await engine.until((line) => line.event === "ask.cancelled", from)).requestId, asked.requestId);
  assert.match((await engine.request("answer", { requestId: asked.requestId, allow: true, optionId: "allow" })).error ?? "", /no longer waiting/);
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask.heard" || line.event === "mac.screenshot"), false);
});

test("Stop on the thread takes a card up after its call away, in the turn it stops", async (t) => {
  const { engine, url, reply, cwd } = await thread(t, "stopped");
  const from = engine.lines.length;
  const first = call(url, "screenshot", { app: "molten" });
  await reply("mac.find", from, molten);
  const asked = await engine.until((line) => line.event === "ask", from);
  assert.equal((await first).answered, false);
  await engine.request("send", { threadId: "stopped", cwd, text: "slow", permissionMode: "default", provider: "codex", mac: true });
  await engine.until((line) => line.event === "text" && line.threadId === "stopped", from);
  await engine.request("interrupt", { threadId: "stopped" });
  assert.equal((await engine.until((line) => line.event === "turn.done", from)).stopReason, "interrupted");
  assert.equal((await engine.until((line) => line.event === "ask.cancelled", from)).requestId, asked.requestId);
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask.heard" || line.event === "mac.screenshot"), false);
});
