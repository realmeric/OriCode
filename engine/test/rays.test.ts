// Rays through the real engine: a head on a stand-in Codex whose thread allows workers, and the
// test in the head model's place, calling OriCode's tools over MCP the way the head's agent would.
// Workers run on the stand-in Codex and a stand-in ACP agent as OpenCode, so nothing reaches a model.
import { execFileSync } from "node:child_process";
import { mkdtemp, readFile, realpath, writeFile, chmod } from "node:fs/promises";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import type { SDKUserMessage } from "@anthropic-ai/claude-agent-sdk";
import { toolsConfig } from "../codex.ts";
import { goesOn } from "../rays.ts";
import { brevity, drawing, scratch, told } from "../provider.ts";
import { Thread } from "../thread.ts";
import { choosingLead, menuTools, opening, suggesting } from "../threads.ts";
import { lead } from "../ultracode.ts";
import { engineWith, sandbox, standInCli } from "./engine.ts";

/// What a thread with no rays is told of its tools.
const mayOpen = `${opening}\n\n${suggesting}`;

/// A folder with a repository in it and one commit.
async function repository(): Promise<string> {
  // Left unresolved, under /var, which git gives as /private/var, as it gives /tmp.
  const folder = await mkdtemp(join(tmpdir(), "oricode-rays-"));
  const git = (...args: string[]) => execFileSync("git", args, { cwd: folder });
  git("init", "-q", "-b", "main");
  git("config", "user.name", "Stand-in");
  git("config", "user.email", "stand-in@example.com");
  await writeFile(join(folder, "greet.ts"), "export const greet = () => 'hi';\n");
  git("add", "-A");
  git("commit", "-q", "-m", "First");
  return folder;
}

/// Codex and OpenCode as stand-ins on the engine's PATH, logging what they're sent.
async function agents(bin: string, logs: string): Promise<void> {
  const codex = new URL("./fixtures/codex-app-server.ts", import.meta.url).pathname;
  const acp = new URL("./fixtures/acp-agent.ts", import.meta.url).pathname;
  await writeFile(join(bin, "codex"), `#!/bin/sh\nexport CODEX_LOG='${join(logs, "codex.log")}'\ncase "$*" in\n  --version) echo "codex-cli 9.9.9" ;;\n  *) exec "${process.execPath}" "${codex}" "$@" ;;\nesac\n`);
  await writeFile(join(bin, "opencode"), `#!/bin/sh\nexport ACP_LOG='${join(logs, "acp.log")}'\ncase "$1" in\n  --version) echo "1.18.32" ;;\n  acp) exec "${process.execPath}" "${acp}" ;;\n  models) printf 'small\\n{\\n  "id": "small",\\n  "name": "Small",\\n  "variants": {}\\n}\\n' ;;\nesac\n`);
  await chmod(join(bin, "codex"), 0o755);
  await chmod(join(bin, "opencode"), 0o755);
}

async function logged(file: string): Promise<any[]> {
  return (await readFile(file, "utf8")).trim().split("\n").map((line) => JSON.parse(line));
}

/// One MCP request to the head's tools, as the head's agent sends it.
async function mcp(url: string, method: string, params: object = {}): Promise<any> {
  const response = await fetch(url, { method: "POST", headers: { "content-type": "application/json", accept: "application/json, text/event-stream" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
  assert.equal(response.status, 200);
  return (await response.json()).result;
}

/// A tool's answer, parsed, or its error's words.
async function call(url: string, name: string, args: object = {}): Promise<any> {
  const result = await mcp(url, "tools/call", { name, arguments: args });
  const text = result.content[0].text;
  return result.isError ? { error: text } : JSON.parse(text);
}

/// An engine with a Codex head in a repository whose thread lets its workers use Codex and OpenCode,
/// on Ask unless it says, so what its workers ask comes to the thread.
async function head(t: { after: (fn: () => unknown) => void }, threadId: string, permissionMode = "default") {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const cwd = await repository();
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") }, opencode: { path: join(bin, "opencode") } } });
  const send = { threadId, cwd, text: "hello", permissionMode, provider: "codex", rays: ["codex/gpt-small", "opencode/small", "codex/gpt-large"] };
  assert.deepEqual((await engine.request("send", send)).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === threadId);
  const started = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start");
  const url: string = started.params.config["mcp_servers.oricode"].url;
  return { engine, cwd, logs, url, started };
}

const git = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, encoding: "utf8" });

test("a Codex head gets the tools as one more MCP server beside the user's own, which its calls needn't be approved for", () => {
  assert.deepEqual(toolsConfig("http://127.0.0.1:1/x"), {
    "mcp_servers.oricode": { url: "http://127.0.0.1:1/x", tool_timeout_sec: 600, default_tools_approval_mode: "approve" },
  });
});

test("a head is told its rays in its own instructions, and lists and starts only those", async (t) => {
  const { engine, url, logs, started } = await head(t, "k198");
  const rays = "codex gpt-small, opencode small, codex gpt-large";
  const init = await mcp(url, "initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "codex", version: "9" } });
  // Codex hears it as developer instructions, after what every session is told of the window,
  // and the user's prompt is left as it was; its tools' server doesn't say it again.
  assert.ok(started.params.developerInstructions.startsWith(`${drawing}\n\nYou are this thread's head. The user picked these rays for it, as start_worker's agent and model: ${rays}. Use them: `));
  assert.equal(init.instructions, undefined);
  const turn = (await logged(join(logs, "codex.log"))).find((message) => message.method === "turn/start");
  assert.equal(JSON.stringify(turn.params.input).includes("rays"), false);
  const listed = await call(url, "list_agents");
  assert.deepEqual(
    listed.agents.map((agent: any) => [agent.id, agent.models.map((model: { id: string; name: string }) => [model.id, model.name])]),
    [
      ["codex", [["gpt-small", "GPT Small"], ["gpt-large", "GPT Large"]]],
      ["opencode", [["small", "Small"]]],
    ],
  );
  assert.match((await call(url, "start_worker", { agent: "codex", model: "gpt-huge", task: "x" })).error, /^codex gpt-huge isn't one of this thread's rays: codex gpt-small, opencode small, codex gpt-large\. start_worker takes only those\.$/);
  assert.match((await call(url, "start_worker", { agent: "cursor", task: "x" })).error, /^cursor isn't one of this thread's rays/);
  // With no model, an agent's first ray.
  const worker = await call(url, "start_worker", { agent: "opencode", task: "look" });
  assert.equal(worker.model, "small");
  await call(url, "worker_result", { worker: worker.worker, wait: true });
  // Two given the same task are told apart by the titles the head gave them.
  const task = "Read every file under src and list the functions that take more than three arguments, with their files.";
  const first = await call(url, "start_worker", { agent: "opencode", title: "List long signatures in src", task });
  const second = await call(url, "start_worker", { agent: "opencode", title: "Check the list again", task });
  assert.equal((await call(url, "worker_status", { worker: first.worker })).task, "List long signatures in src");
  assert.equal((await call(url, "worker_status", { worker: second.worker })).task, "Check the list again");
  for (const started of [first, second]) await call(url, "worker_result", { worker: started.worker, wait: true });
  await engine.end();
});

test("a head starts workers on Codex and OpenCode, reads their status and results, messages one, and merges the isolated one's edits", async (t) => {
  const { engine, cwd, url } = await head(t, "k193");
  const init = await mcp(url, "initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "codex", version: "9" } });
  assert.equal(init.serverInfo.name, "oricode");
  assert.equal(init.protocolVersion, "2025-06-18");
  assert.deepEqual(
    (await mcp(url, "tools/list")).tools.map((tool: { name: string }) => tool.name),
    ["list_agents", "start_worker", "worker_status", "worker_result", "message_worker", "stop_worker", "merge_worker", "open_thread", "message_thread", "wait_thread", "stop_thread", "merge_thread", "finish_merge", "suggest_thread", "list_threads", "read_thread", "read_plan", "add_tasks", "claim_task", "update_task", "wait_plan", "claim_lock", "release_lock", ...menuTools.map((tool) => tool.name)],
  );

  const from = engine.lines.length;
  const writer = await call(url, "start_worker", { agent: "codex", model: "gpt-small", task: "write greet.test.ts", isolated: true });
  assert.equal(writer.worker, "worker-1");
  assert.match(writer.branch, /^oricode\/ray-/);
  assert.equal(writer.folder, join(await realpath(cwd), ".worktrees", writer.branch.slice("oricode/".length)));
  const reviewer = await call(url, "start_worker", { agent: "opencode", task: "review greet.test.ts" });
  assert.equal(reviewer.worker, "worker-2");
  assert.equal(reviewer.folder, cwd);

  // Both are heads in the thread's list, each with the agent it runs on.
  const both = await engine.until((line) => line.event === "heads" && line.threadId === "k193" && line.heads.length === 2, from);
  assert.deepEqual(
    both.heads.map((entry: any) => [entry.id, entry.kind, entry.agent, entry.model, entry.label, entry.worker]),
    [
      ["worker-1", "agent", "codex", "gpt-small", "write greet.test.ts", true],
      ["worker-2", "agent", "opencode", "small", "review greet.test.ts", true],
    ],
  );
  // Not watched, so no detail.
  assert.equal(both.heads[0].tokens, undefined);

  const written = await call(url, "worker_result", { worker: "worker-1", wait: true });
  assert.equal(written.state, "done");
  assert.equal(written.text, "Wrote greet.test.ts.");
  assert.deepEqual(written.files, [{ path: "greet.test.ts", added: 1, deleted: 0 }]);
  assert.equal(written.summary, "1 file, +1 −0");
  assert.equal(written.branch, writer.branch);
  // Its edit is on its branch, and not yet in the thread's folder.
  assert.equal(existsSync(join(cwd, "greet.test.ts")), false);
  assert.match(git(cwd, "log", "--oneline", writer.branch, "-1"), /write greet\.test\.ts/);

  const review = await call(url, "worker_result", { worker: "worker-2", wait: true });
  assert.equal(review.text, "Looks right to me.");
  const status = await call(url, "worker_status", { worker: "worker-1" });
  assert.equal(status.state, "done");
  assert.equal(status.tokens, 520);
  assert.equal(status.agent, "codex");
  assert.equal(status.step, "Write · greet.test.ts");

  // The reviewer's session answers a message as its next turn.
  assert.equal((await call(url, "message_worker", { worker: "worker-2", text: "hello" })).sent, "as its next turn");
  assert.equal((await call(url, "worker_result", { worker: "worker-2", wait: true })).text, "Hi.");
  // Its turns cost something, which the thread's cost takes in.
  const costs = engine.lines.slice(from).filter((line) => line.event === "worker" && line.worker === "worker-2");
  assert.deepEqual(costs.map((line) => [line.threadId, line.agent, line.costUSD]), [["k193", "opencode", 0.01]]);

  const merged = await call(url, "merge_worker", { worker: "worker-1" });
  assert.equal(merged.merged, true);
  assert.equal(merged.conflicts, undefined);
  assert.deepEqual(merged.files, [{ path: "greet.test.ts", added: 1, deleted: 0 }]);
  // Squashed in, uncommitted, for the review.
  assert.equal(await readFile(join(cwd, "greet.test.ts"), "utf8"), "test('greets', () => {});\n");
  assert.equal(git(cwd, "log", "--oneline").trim().split("\n").length, 1);
  const credited = engine.lines.slice(from).find((line) => line.event === "worker" && line.merged);
  assert.equal(credited.worker, "worker-1");
  assert.equal(credited.agent, "codex");
  assert.equal(credited.label, "write greet.test.ts");
  assert.deepEqual(credited.files, [{ path: join(await realpath(cwd), "greet.test.ts"), hunks: [{ oldStart: 0, newStart: 1, lines: ["+test('greets', () => {});"] }] }]);

  // A worker that worked in the thread's folder has nothing to merge.
  assert.match((await call(url, "merge_worker", { worker: "worker-2" })).error, /own folder/);
  // A worker it doesn't have.
  assert.match((await call(url, "worker_status", { worker: "worker-9" })).error, /no worker called worker-9/);
  await engine.end();
});

test("a worker's ask goes to the head's thread labelled with its agent and task and named by its thread, and the answer goes back to it", async (t) => {
  const { engine, url } = await head(t, "k193-ask");
  const from = engine.lines.length;
  await call(url, "start_worker", { agent: "opencode", task: "work" });
  const ask = await engine.until((line) => line.event === "ask", from);
  assert.equal(ask.threadId, "k193-ask");
  assert.deepEqual(ask.worker, { id: "worker-1", agent: "opencode", label: "work" });
  // Named by the worker's thread in the app, which the ask is counted under there.
  const thread = engine.lines.slice(from).find((line) => line.event === "agent.thread");
  assert.equal(ask.agentId, thread.agentId);
  assert.deepEqual(ask.choices.map((choice: { id: string }) => choice.id), ["once", "always", "reject"]);
  assert.deepEqual((await engine.request("answer", { requestId: ask.requestId, allow: true, optionId: "once" })).result, { ok: true });
  const result = await call(url, "worker_result", { worker: "worker-1", wait: true });
  assert.equal(result.state, "done");
  assert.equal(result.text, "Let me look.Done.");
  // Its edit landed in the thread's folder, so the thread hears which ray made it, with what it cost.
  const credited = engine.lines.slice(from).find((line) => line.event === "worker");
  assert.equal(credited.costUSD, 0.25);
  assert.deepEqual(credited.files.map((file: { path: string }) => file.path), ["/w/a.txt"]);
  // Nothing of the worker's own reaches the app under an id it has no thread for.
  assert.equal(engine.lines.slice(from).some((line) => typeof line.threadId === "string" && line.threadId.includes("/worker-")), false);
  await engine.end();
});

test("a worker of a thread on Don't ask asks nothing: what its agent asks is answered once", async (t) => {
  const { engine, url } = await head(t, "k193-dont", "bypassPermissions");
  const from = engine.lines.length;
  await call(url, "start_worker", { agent: "opencode", task: "work" });
  assert.equal((await call(url, "worker_result", { worker: "worker-1", wait: true })).state, "done");
  assert.equal(engine.lines.slice(from).some((line) => line.event === "ask"), false);
  await engine.end();
});

test("Stop on the head stops its workers, a worker's row stops that worker, and detail comes only while watched", async (t) => {
  const { engine, url } = await head(t, "k193-stop");
  await engine.request("heads.watch", { threadId: "k193-stop", on: true });
  const from = engine.lines.length;
  await call(url, "start_worker", { agent: "codex", task: "slow" });
  await call(url, "start_worker", { agent: "opencode", task: "wait" });
  await call(url, "start_worker", { agent: "codex", task: "slow" });
  const three = await engine.until((line) => line.event === "heads" && line.heads.length === 3, from);
  assert.deepEqual(Object.keys(three.heads[0]).sort(), ["agent", "background", "cost", "depth", "id", "kind", "label", "model", "startedAt", "step", "tokens", "toolUseId", "tools", "type", "worker"]);

  // Stop on worker-3's row.
  assert.deepEqual((await engine.request("task.stop", { threadId: "k193-stop", taskId: "worker-3" })).result, { ok: true });
  assert.equal((await call(url, "worker_result", { worker: "worker-3", wait: true })).state, "stopped");

  // Stop on the head: the others stop, the ask the ACP worker was waiting on goes, and the list empties.
  const ask = await engine.until((line) => line.event === "ask" && line.threadId === "k193-stop", from);
  await engine.request("interrupt", { threadId: "k193-stop" });
  assert.equal((await call(url, "worker_result", { worker: "worker-1", wait: true })).state, "stopped");
  assert.equal((await call(url, "worker_result", { worker: "worker-2", wait: true })).state, "stopped");
  await engine.until((line) => line.event === "ask.cancelled" && line.requestId === ask.requestId, from);
  await engine.until((line) => line.event === "heads" && line.threadId === "k193-stop" && line.heads.length === 0, from);
  await engine.end();
});

test("a worker is a thread under its head's in the app: told as it starts and ends, its events as the thread's own, Stop through its own task, a steered message, and a turn that never starts", async (t) => {
  const { engine, cwd, url } = await head(t, "k291");
  const from = engine.lines.length;
  await call(url, "start_worker", { agent: "codex", model: "gpt-small", task: "write greet.test.ts" });
  assert.equal((await call(url, "worker_result", { worker: "worker-1", wait: true })).state, "done");
  await engine.until((line) => line.event === "agent.thread" && line.state === "done", from);
  const threads = engine.lines.slice(from).filter((line) => line.event === "agent.thread");
  assert.deepEqual(
    threads.map((line) => [line.threadId, line.task, line.kind, line.label, line.state, line.agent, line.model, line.result ?? null]),
    [
      ["k291", "worker-1", "worker", "write greet.test.ts", "running", "codex", "gpt-small", null],
      ["k291", "worker-1", "worker", "write greet.test.ts", "done", "codex", "gpt-small", "Wrote greet.test.ts."],
    ],
  );
  // Its key outlives this engine, whose next would count from worker-1 again.
  assert.notEqual(threads[0].agentId, "worker-1");
  assert.equal(threads[1].agentId, threads[0].agentId);
  const said = engine.lines.slice(from).filter((line) => line.event === "worker.said");
  assert.equal(said.every((line) => line.threadId === "k291" && line.agentId === threads[0].agentId), true);
  const events = said.map((line) => line.said);
  assert.deepEqual(events[0], { event: "user", text: "write greet.test.ts" });
  assert.deepEqual([...new Set(events.map((event) => event.event))], ["user", "turn.started", "tool.use", "tool.result", "text", "turn.done"]);
  // The head's thread takes its cost in, and the worker's session is its own.
  assert.equal(events.some((event) => "costUSD" in event || "sessionId" in event || "threadId" in event), false);

  const slow = await call(url, "start_worker", { agent: "codex", task: "slow" });
  const running = await engine.until((line) => line.event === "agent.thread" && line.task === slow.worker && line.state === "running", from);
  assert.deepEqual((await engine.request("task.stop", { threadId: "k291", taskId: running.task })).result, { ok: true });
  const stopped = await engine.until((line) => line.event === "agent.thread" && line.task === slow.worker && line.state !== "running", from);
  assert.equal(stopped.state, "stopped");

  // A message steered into a worker's turn is in its thread, as one taken up mid-turn.
  const steered = await call(url, "start_worker", { agent: "codex", task: "slow" });
  const key = (await engine.until((line) => line.event === "agent.thread" && line.task === steered.worker, from)).agentId;
  await engine.until((line) => line.event === "worker.said" && line.agentId === key && line.said.event === "text", from);
  assert.equal((await call(url, "message_worker", { worker: steered.worker, text: "go on" })).sent, "into its turn");
  await engine.until((line) => line.event === "agent.thread" && line.agentId === key && line.state === "done", from);
  const steeredSaid = engine.lines.slice(from).filter((line) => line.event === "worker.said" && line.agentId === key).map((line) => line.said);
  assert.deepEqual(steeredSaid.filter((event) => event.event === "user"), [{ event: "user", text: "slow" }, { event: "user", text: "go on", midTurn: true }]);

  // One whose folder has gone fails before its turn starts, and its thread is told the turn ended.
  const isolated = await call(url, "start_worker", { agent: "codex", task: "hello", isolated: true });
  assert.equal((await call(url, "worker_result", { worker: isolated.worker, wait: true })).state, "done");
  git(cwd, "worktree", "remove", "--force", isolated.folder);
  const goneFrom = engine.lines.length;
  assert.equal((await call(url, "message_worker", { worker: isolated.worker, text: "again" })).state, "failed");
  const failed = await engine.until((line) => line.event === "agent.thread" && line.task === isolated.worker && line.state === "failed", goneFrom);
  assert.match(failed.result, /isn't where it was/);
  const goneSaid = engine.lines.slice(goneFrom).filter((line) => line.event === "worker.said" && line.agentId === failed.agentId).map((line) => line.said.event);
  assert.deepEqual(goneSaid, ["user", "error", "turn.done"]);
  await engine.end();
});

test("an OpenCode head names the tools in session/new, since it takes MCP over HTTP", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const cwd = await repository();
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { opencode: { path: join(bin, "opencode") }, codex: { path: join(bin, "codex") } } });
  await engine.request("send", { threadId: "k193-acp", cwd, text: "hello", permissionMode: "default", provider: "opencode", rays: ["codex/gpt-large"] });
  await engine.until((line) => line.event === "turn.done");
  const opened = (await logged(join(logs, "acp.log"))).find((message) => message.method === "session/new");
  assert.equal(opened.params.mcpServers.length, 1);
  assert.deepEqual({ ...opened.params.mcpServers[0], url: "" }, { type: "http", name: "oricode", url: "", headers: [] });
  // An ACP agent has no system prompt OriCode can add to, so it hears the lead from the server.
  assert.match((await mcp(opened.params.mcpServers[0].url, "initialize", { protocolVersion: "2025-06-18" })).instructions, /^You are this thread's head\. [\s\S]*In OriCode you work as a lead/);
  assert.equal((await call(opened.params.mcpServers[0].url, "list_agents")).agents[0].id, "codex");
  await engine.end();
});

test("workflows on a Codex model without ultra are OriCode's: the head is told to fan out on its own model at the thread's level, and its workers take that level unless told another", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const cwd = await repository();
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const small = (await engine.request("models.list", { provider: "codex" })).result.models.find((model: { id: string }) => model.id === "gpt-small");
  assert.deepEqual([small.ultra, small.ultraRays], [true, true]);
  // No rays picked: the workflows' ray is the head's own model, and the head hears so where it hears of rays.
  await engine.request("send", { threadId: "k199", cwd, text: "hello", model: "gpt-small", effort: "medium", workflows: true, permissionMode: "bypassPermissions", provider: "codex" });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k199");
  const sent = await logged(join(logs, "codex.log"));
  const opened = sent.find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  assert.match(opened.developerInstructions, /workflows are on: .*start_worker on these rays, as its agent and model: codex gpt-small\./);
  assert.equal((await mcp(url, "initialize", { protocolVersion: "2025-06-18" })).instructions, undefined);
  assert.deepEqual((await call(url, "list_agents")).agents.map((agent: any) => [agent.id, agent.models.map((model: { id: string }) => model.id)]), [["codex", ["gpt-small"]]]);
  const start = sent.find((message) => message.method === "turn/start").params;
  assert.equal(start.effort, "medium");
  assert.equal(start.input[0].text, `${lead}\n\nhello`);

  const inheriting = await call(url, "start_worker", { agent: "codex", model: "gpt-small", task: "hello" });
  await call(url, "worker_result", { worker: inheriting.worker, wait: true });
  const told = await call(url, "start_worker", { agent: "codex", model: "gpt-small", effort: "low", task: "again" });
  await call(url, "worker_result", { worker: told.worker, wait: true });
  const workers = (await logged(join(logs, "codex.log"))).filter((message) => message.method === "turn/start").slice(1).map((message) => message.params);
  assert.deepEqual(workers.map((worker) => [worker.effort, worker.input[0].text]), [["medium", "hello"], ["low", "again"]]);
  await engine.end();
});

test("concise replies are asked for in the engine's words, ahead of a head's rays, and only when Settings asks", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-concise-logs-"));
  await agents(bin, logs);
  const cwd = await repository();
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const send = { threadId: "k222", cwd, text: "hello", permissionMode: "bypassPermissions", provider: "codex" };
  await engine.request("send", { ...send, concise: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k222");
  await engine.request("send", send);
  await engine.until((line, ) => line.event === "turn.done" && line.threadId === "k222", engine.lines.length);
  const opened = (await logged(join(logs, "codex.log"))).filter((message) => message.method === "thread/start" || message.method === "thread/resume").map((message) => message.params.developerInstructions);
  assert.deepEqual(opened, [told(`${brevity}\n\n${mayOpen}`), told(mayOpen)]);
  await engine.end();
});

test("a thread without a folder is told its folder is a scratch one, ahead of concise replies", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-nofolder-logs-"));
  await agents(bin, logs);
  const cwd = await mkdtemp(join(tmpdir(), "oricode-nofolder-"));
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const send = { threadId: "nofolder", cwd, text: "hello", permissionMode: "bypassPermissions", provider: "codex" };
  await engine.request("send", { ...send, noFolder: true, concise: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "nofolder");
  await engine.request("send", { ...send, noFolder: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "nofolder", engine.lines.length);
  const opened = (await logged(join(logs, "codex.log"))).filter((message) => message.method === "thread/start" || message.method === "thread/resume").map((message) => message.params.developerInstructions);
  assert.deepEqual(opened, [told(`${scratch}\n\n${brevity}\n\n${mayOpen}`), told(`${scratch}\n\n${mayOpen}`)]);
  await engine.end();
});

test("Claude Code in a thread without a folder is told so in what's appended to its system prompt", async (t) => {
  const { env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-nofolder-claude-"));
  const log = join(logs, "claude.log");
  // A `claude` that keeps what the SDK writes to it, the first of which opens the session. Signed
  // out, so nothing but a send starts it.
  await writeFile(env.ORICODE_CLAUDE!, `#!/bin/sh\ncase "$1" in\n  --version) echo "9.9.9 (Claude Code)" ;;\n  auth) echo '{"loggedIn": false}'; exit 1 ;;\n  *) exec cat >> '${log}' ;;\nesac\n`);
  const cwd = await mkdtemp(join(tmpdir(), "oricode-nofolder-"));
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello");
  const opening = async (from: number): Promise<any[]> => {
    for (let waited = 0; waited < 200; waited++) {
      const written = await readFile(log, "utf8").catch(() => "");
      const opened = written.split("\n").slice(0, -1).map((line) => JSON.parse(line)).filter((message) => message.request?.subtype === "initialize");
      if (opened.length > from) return opened;
      await new Promise((done) => setTimeout(done, 50));
    }
    throw new Error("claude was never started");
  };
  void engine.request("send", { threadId: "nofolder-claude", cwd, text: "hello", permissionMode: "default", noFolder: true });
  const first = await opening(0);
  assert.equal(first[0].request.appendSystemPrompt, told(`${scratch}\n\n${mayOpen}`));
  // A thread in a folder of the user's hears nothing of it.
  void engine.request("send", { threadId: "folder-claude", cwd, text: "hello", permissionMode: "default" });
  const both = await opening(1);
  assert.equal(both[1].request.appendSystemPrompt, told(mayOpen));
});

test("a Claude head gets the tools as an HTTP server loaded with its prompt, allows its own calls to them, and starts again without them", async () => {
  const launched: any[] = [];
  const launch = ((args: { prompt: AsyncIterable<SDKUserMessage>; options: any }) => {
    launched.push(args.options);
    return {
      async *[Symbol.asyncIterator]() {
        await new Promise(() => {});
      },
      initializationResult: () => Promise.reject(new Error("no CLI here")),
      close: () => {},
      interrupt: async () => {},
    };
  }) as never;
  const cwd = await mkdtemp(join(tmpdir(), "oricode-rays-claude-"));
  const thread = new Thread("k193-claude", "claude", launch);
  await thread.send({ threadId: "k193-claude", cwd, text: "Go", permissionMode: "default", tools: "http://127.0.0.1:1/head", instructions: "Your rays." });
  assert.deepEqual(launched[0].mcpServers, { oricode: { type: "http", url: "http://127.0.0.1:1/head", timeout: 600_000 } });
  // Told that the window draws, and its rays, in its system prompt, after Claude Code's own.
  assert.deepEqual(launched[0].systemPrompt, { type: "preset", preset: "claude_code", append: `${drawing}\n\nYour rays.` });
  const allowed = await launched[0].canUseTool("mcp__oricode__start_worker", { agent: "codex" }, { signal: new AbortController().signal, toolUseID: "c1" });
  assert.deepEqual(allowed, { behavior: "allow", updatedInput: { agent: "codex" } });
  // The five that only read are allowed by name in every mode, Auto's check included, and nothing that acts is.
  assert.deepEqual(launched[0].allowedTools, ["mcp__oricode__wait_thread", "mcp__oricode__wait_plan", "mcp__oricode__list_threads", "mcp__oricode__read_thread", "mcp__oricode__read_plan"]);
  thread.close();
  await thread.send({ threadId: "k193-claude", cwd, text: "Again", permissionMode: "default" });
  assert.equal(launched.length, 2);
  assert.equal(launched[1].mcpServers, undefined);
  assert.equal(launched[1].allowedTools, undefined);
  assert.deepEqual(launched[1].systemPrompt, { type: "preset", preset: "claude_code", append: drawing });
  thread.close();
});

/// An engine with a Codex head on gpt-small whose head chooses, Heads choose being on: the app
/// offers both Codex models, keeps heads off gpt-large, and hasn't read OpenCode's models yet.
async function chooser(t: { after: (fn: () => unknown) => void }, threadId: string, choose: object) {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const cwd = await repository();
  const engine = engineWith(env);
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") }, opencode: { path: join(bin, "opencode") } } });
  const send = { threadId, cwd, text: "hello", model: "gpt-small", effort: "low", permissionMode: "bypassPermissions", provider: "codex", choose };
  return { engine, logs, send, cwd };
}

test("a head that chooses is told so, lists every model it may use, starts a worker on one at the level it names, and moves itself with a reason", async (t) => {
  const { engine, logs, send } = await chooser(t, "k287", { models: ["codex/gpt-small", "codex/gpt-large"], unread: ["opencode"], keepOff: ["codex/gpt-large"], spent: 0 });
  assert.deepEqual((await engine.request("send", send)).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k287");
  const sent = await logged(join(logs, "codex.log"));
  const opened = sent.find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  const init = opened.developerInstructions.slice(drawing.length + 2);
  assert.match(init, /^You run this thread: you choose which models do its work/);
  // Its parts go to workers, so it isn't told to open threads for them, only what threads are.
  assert.equal(init.includes("first open a thread for each part"), false);
  assert.match(init, /Those tools are the oricode MCP server's, and with them you do to the user's other threads/);
  assert.ok(sent.find((message) => message.method === "turn/start").params.input[0].text.startsWith(`${choosingLead("gpt-small", "low")}\n\nhello`));
  assert.ok((await mcp(url, "tools/list")).tools.some((tool: { name: string }) => tool.name === "change_my_model"));

  const listed = await call(url, "list_agents");
  assert.deepEqual(listed.you, { agent: "codex", model: "gpt-small", level: "low" });
  assert.equal(listed.budget, undefined);
  // gpt-large is kept off; OpenCode's list, which the app hadn't read, comes from its CLI.
  assert.deepEqual(
    listed.agents.map((agent: any) => [agent.id, agent.models.map((model: any) => [model.id, model.levels ?? null])]),
    [
      ["codex", [["gpt-small", ["low", "medium", "high"]]]],
      ["opencode", [["small", []]]],
    ],
  );
  const chosen = (await mcp(url, "tools/list")).tools.find((tool: { name: string }) => tool.name === "start_worker");
  assert.deepEqual(chosen.inputSchema.required, ["agent", "model", "title", "task", "reason"]);
  assert.match((await call(url, "start_worker", { agent: "codex", task: "x", reason: "x" })).error, /^Name the model in `model`/);
  assert.match((await call(url, "start_worker", { agent: "codex", model: "gpt-small", task: "x" })).error, /^Say why this model at this level in `reason`/);
  assert.match((await call(url, "start_worker", { agent: "codex", model: "gpt-large", task: "x", reason: "x" })).error, /^codex gpt-large isn't one of the models you may use: codex gpt-small, opencode small\./);
  const before = engine.lines.length;
  const worker = await call(url, "start_worker", { agent: "codex", model: "gpt-small", effort: "high", task: "look\nclosely", reason: "Reading needs care, so high" });
  assert.equal(worker.effort, "high");
  // The choice goes to the app with its reason, for ⌘I.
  const chose = engine.lines.slice(before).find((line) => line.event === "head.chose");
  assert.deepEqual({ ...chose }, { event: "head.chose", threadId: "k287", worker: worker.worker, agent: "codex", model: "gpt-small", name: "GPT Small", effort: "high", label: "look", reason: "Reading needs care, so high" });
  await call(url, "worker_result", { worker: worker.worker, wait: true });
  const turns = (await logged(join(logs, "codex.log"))).filter((message) => message.method === "turn/start");
  assert.equal(turns.at(-1).params.effort, "high");

  assert.match((await call(url, "change_my_model", { effort: "high" })).error, /^Say why in `reason`/);
  assert.match((await call(url, "change_my_model", { model: "gpt-large", reason: "x" })).error, /^gpt-large isn't one of the Codex models you may move to: gpt-small\./);
  assert.match((await call(url, "change_my_model", { effort: "max", reason: "x" })).error, /^GPT Small has no max level\. Its levels: low, medium, high\./);
  assert.match((await call(url, "change_my_model", { effort: "low", reason: "x" })).error, /^You're on GPT Small at low already\./);
  const from = engine.lines.length;
  const moved = await call(url, "change_my_model", { effort: "high", reason: "The migration touches every table" });
  // Codex takes a level with each turn, so the move holds from its next one, which the app sends.
  assert.deepEqual(moved, { model: "gpt-small", level: "high", takesEffect: "from your next turn" });
  const told = engine.lines.slice(from).find((line) => line.event === "head.changed");
  assert.deepEqual({ ...told }, { event: "head.changed", threadId: "k287", agent: "codex", model: "gpt-small", name: "GPT Small", modelChanged: false, effort: "high", reason: "The migration touches every table", live: false });
  assert.deepEqual((await call(url, "list_agents")).you, { agent: "codex", model: "gpt-small", level: "high" });
  await engine.end();
});

test("a head that chooses fans out through a plan that runs: each task names its model and why, which ⌘I keeps, and wait_plan waits on the app", async (t) => {
  const { engine, logs, send } = await chooser(t, "k297", { models: ["codex/gpt-small", "codex/gpt-large"], unread: [], keepOff: [], spent: 0 });
  assert.deepEqual((await engine.request("send", send)).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k297");
  const opened = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  assert.match(opened.developerInstructions, /write every part as a task of the project's plan with add_tasks and `run`/);
  assert.ok(choosingLead("gpt-small", "low").includes("add_tasks and `run`"));
  assert.ok(choosingLead("gpt-small", "low", true).includes("start_worker"));

  const tasks = [
    { title: "Write a.py", done: "a.py runs", message: "Write a.py.", agent: "codex", model: "gpt-small", effort: "low", worktree: true, reason: "Mechanical, so small at low" },
    { title: "Test a.py", done: "its tests pass", waitsOn: [1], message: "Test a.py.", model: "large", reason: "Tests need care, so large" },
  ];
  assert.match((await call(url, "add_tasks", { run: true, tasks: [{ title: "Write a.py", done: "x", model: "gpt-small", reason: "x" }] })).error, /^With run, each task needs the first message its thread is sent, in `message`: Write a\.py has none\./);
  assert.match((await call(url, "add_tasks", { run: true, tasks: [{ title: "Write a.py", done: "x", message: "go", reason: "x" }] })).error, /^Name the model for Write a\.py in `model`/);
  assert.match((await call(url, "add_tasks", { run: true, tasks: [{ title: "Write a.py", done: "x", message: "go", model: "gpt-small" }] })).error, /^Say why this model at this level for Write a\.py in `reason`/);
  const from = engine.lines.length;
  const adding = call(url, "add_tasks", { run: true, tasks });
  const asked = await engine.until((line) => line.event === "plan.add", from);
  assert.equal(asked.run, true);
  assert.deepEqual(asked.tasks, tasks.map((task) => ("waitsOn" in task ? { ...task, waitsOn: ["1"] } : task)));
  const added = [{ id: "T1", model: "gpt-small" }, { id: "T2", model: "gpt-large" }];
  await engine.request("app.reply", { requestId: asked.requestId, result: { added } });
  assert.deepEqual(await adding, { added });
  // Each task's model and why go to the app for ⌘I, as a worker's do: the model the app took, and the second at the head's level, which it has.
  const chose = engine.lines.slice(from).filter((line) => line.event === "head.chose").map(({ event, ...rest }) => rest);
  assert.deepEqual(chose, [
    { threadId: "k297", worker: "T1", agent: "codex", model: "gpt-small", name: "GPT Small", effort: "low", label: "Write a.py", reason: "Mechanical, so small at low" },
    { threadId: "k297", worker: "T2", agent: "codex", model: "gpt-large", name: "GPT Large", effort: "low", label: "Test a.py", reason: "Tests need care, so large" },
  ]);

  const waitFrom = engine.lines.length;
  const waiting = call(url, "wait_plan");
  const wait = await engine.until((line) => line.event === "plan.wait", waitFrom);
  assert.deepEqual({ ...wait, requestId: undefined }, { event: "plan.wait", threadId: "k297", requestId: undefined });
  await engine.request("app.reply", { requestId: wait.requestId, result: { ended: [{ id: "T1", state: "done", merge: true }], planDone: false } });
  assert.deepEqual(await waiting, { ended: [{ id: "T1", state: "done", merge: true }], planDone: false });
  await engine.end();
});

test("a head running workflows doesn't choose though the send says choose: Claude Code's own, and Codex's at max", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const claude = await standInCli(bin, "claude-spend", "claude-spend.ts", { CLAUDE_SPEND_STATE: join(logs, "spend.json"), CLAUDE_SPEND_LOG: join(logs, "spend.log"), CLAUDE_SPEND_COSTS: "0,0" });
  const cwd = await repository();
  const engine = engineWith({ ...env, ORICODE_CLAUDE: claude });
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const choose = { models: ["claude/haiku", "codex/gpt-small"], unread: [], keepOff: [], spent: 0 };
  const tools = async (url: string) => (await mcp(url, "tools/list")).tools.map((tool: { name: string }) => tool.name);
  // A Claude head's tools are in the --mcp-config of the CLI the send just started.
  const claudeUrl = async () => {
    const launched = (await readFile(join(logs, "spend.log"), "utf8")).trim().split("\n").map((line) => JSON.parse(line) as string[]).filter((args) => args.includes("--mcp-config")).at(-1)!;
    return JSON.parse(launched[launched.indexOf("--mcp-config") + 1]).mcpServers.oricode.url as string;
  };
  for (const [threadId, workflows] of [["k293-claude", true], ["k293-claude-chooses", false]] as const) {
    await engine.request("send", { threadId, cwd, text: "hello", model: "haiku", effort: "high", workflows, permissionMode: "bypassPermissions", provider: "claude", choose });
    await engine.until((line) => line.event === "turn.done" && line.threadId === threadId);
    assert.equal((await tools(await claudeUrl())).includes("change_my_model"), !workflows, threadId);
  }
  await engine.request("send", { threadId: "k293-codex", cwd, text: "hello", model: "gpt-large", effort: "max", workflows: true, permissionMode: "bypassPermissions", provider: "codex", choose });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k293-codex");
  const sent = await logged(join(logs, "codex.log"));
  const url: string = sent.find((message) => message.method === "thread/start").params.config["mcp_servers.oricode"].url;
  const start = sent.find((message) => message.method === "turn/start").params;
  assert.equal(start.effort, "ultra");
  assert.equal(start.input[0].text.startsWith(choosingLead("gpt-large", "max")), false);
  assert.equal((await tools(url)).includes("change_my_model"), false);
  assert.doesNotMatch((await mcp(url, "initialize", { protocolVersion: "2025-06-18" })).instructions ?? "", /^You run this thread/);
  await engine.end();
});

test("with a budget, a thread that has spent it takes no message, and no worker starts on an agent that doesn't say what it spends", async (t) => {
  const { engine, logs, send } = await chooser(t, "k287-budget", { models: ["codex/gpt-small"], unread: [], keepOff: [], budget: 1, spent: 1 });
  assert.match((await engine.request("send", send)).error, /^This thread has spent its \$1 budget\. Raise it or lift it in Settings › Agents to go on\.$/);
  assert.deepEqual((await engine.request("send", { ...send, choose: { models: ["codex/gpt-small"], budget: 0.5, spent: 0.2 } })).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k287-budget");
  const opened = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  assert.match(opened.developerInstructions, /This thread may spend \$0\.50 in all, you and your workers together/);
  const listed = await call(url, "list_agents");
  assert.deepEqual(listed.budget, { usd: 0.5, spent: 0.2, left: 0.3 });
  assert.equal(listed.agents[0].spendCounted, false);
  assert.match((await call(url, "start_worker", { agent: "codex", model: "gpt-small", task: "x", reason: "x" })).error, /^Codex doesn't say what it spends, so with a budget set OriCode can't start a worker on it\./);
  await engine.end();
});

test("a head that chooses may still use a ray the user picked that the menu no longer shows, but none that heads keep off", async (t) => {
  const { engine, logs, send } = await chooser(t, "k287-picked", { models: ["codex/gpt-small"], unread: [], keepOff: ["opencode/small"], spent: 0 });
  assert.deepEqual((await engine.request("send", { ...send, rays: ["codex/gpt-large", "opencode/small"] })).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k287-picked");
  const opened = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  assert.match(opened.developerInstructions, /The user picked these models for this thread, so lean to them: codex gpt-large\./);
  const listed = await call(url, "list_agents");
  assert.deepEqual(
    listed.agents.map((agent: any) => [agent.id, agent.models.map((model: any) => [model.id, model.pickedByUser ?? false])]),
    [["codex", [["gpt-large", true], ["gpt-small", false]]]],
  );
  const worker = await call(url, "start_worker", { agent: "codex", model: "gpt-large", task: "look", reason: "The user picked it" });
  assert.equal(worker.model, "gpt-large");
  await call(url, "worker_result", { worker: worker.worker, wait: true });
  assert.match((await call(url, "start_worker", { agent: "opencode", model: "small", task: "x", reason: "x" })).error, /^opencode small isn't one of the models you may use: codex gpt-large, codex gpt-small\./);
  await engine.end();
});

test("under a budget a head opens no thread and messages none, since what they spend isn't counted in it", async (t) => {
  const { engine, logs, send } = await chooser(t, "k287-open", { models: ["codex/gpt-small"], unread: [], keepOff: [], budget: 1, spent: 0 });
  assert.deepEqual((await engine.request("send", send)).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k287-open");
  const opened = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start").params;
  const url: string = opened.config["mcp_servers.oricode"].url;
  assert.match(opened.developerInstructions, /refuses open_thread, message_thread and add_tasks' run, since another thread's spending isn't this one's\./);
  // Its parts go to workers then, where they're counted.
  assert.match(opened.developerInstructions, /first give each part a worker with start_worker/);
  assert.ok(opened.developerInstructions.includes("add_tasks and `run`, each with") === false);
  const refused = /^This thread has a \$1 budget, and what another thread spends isn't counted in it, so (open_thread|message_thread|add_tasks' run) is off while it's set\. Give the part to a worker with start_worker instead\.$/;
  assert.match((await call(url, "open_thread", { message: "go", reason: "a part", agent: "codex" })).error, refused);
  assert.match((await call(url, "message_thread", { thread: "x", text: "go", reason: "a part" })).error, refused);
  assert.match((await call(url, "add_tasks", { run: true, tasks: [{ title: "a", done: "b", message: "go", model: "gpt-small", reason: "x" }] })).error, refused);
  await engine.end();
});

test("a Claude worker under a budget, started again with its next allowance, counts each turn once though its resumed session reports the turns before", async (t) => {
  const { bin, env } = await sandbox();
  const logs = await mkdtemp(join(tmpdir(), "oricode-rays-logs-"));
  await agents(bin, logs);
  const claude = await standInCli(bin, "claude-spend", "claude-spend.ts", { CLAUDE_SPEND_STATE: join(logs, "spend.json"), CLAUDE_SPEND_LOG: join(logs, "spend.log"), CLAUDE_SPEND_COSTS: "0.4,0.1" });
  const cwd = await repository();
  const engine = engineWith({ ...env, ORICODE_CLAUDE: claude });
  t.after(engine.kill);
  await engine.request("hello", { agents: { codex: { path: join(bin, "codex") } } });
  const send = { threadId: "k287-resume", cwd, text: "hello", model: "gpt-small", permissionMode: "bypassPermissions", provider: "codex", choose: { models: ["claude/haiku"], unread: [], keepOff: [], budget: 2, spent: 0 } };
  assert.deepEqual((await engine.request("send", send)).result, { ok: true });
  await engine.until((line) => line.event === "turn.done" && line.threadId === "k287-resume");
  const url: string = (await logged(join(logs, "codex.log"))).find((message) => message.method === "thread/start").params.config["mcp_servers.oricode"].url;

  const worker = await call(url, "start_worker", { agent: "claude", model: "haiku", task: "one", reason: "Quick" });
  assert.equal(worker.maySpendUSD, 1);
  await call(url, "worker_result", { worker: worker.worker, wait: true });
  assert.equal((await call(url, "worker_status", { worker: worker.worker })).costUSD, 0.4);
  // Its allowance moved, so its CLI starts again on the same session, whose result says 0.5.
  assert.equal((await call(url, "message_worker", { worker: worker.worker, text: "two" })).sent, "as its next turn");
  await call(url, "worker_result", { worker: worker.worker, wait: true });
  assert.ok(Math.abs((await call(url, "worker_status", { worker: worker.worker })).costUSD - 0.5) < 1e-9);
  // The launches that ran its turns, past the one that listed Claude's models.
  const launches = (await readFile(join(logs, "spend.log"), "utf8")).trim().split("\n").map((line) => JSON.parse(line) as string[]).filter((args) => args.includes("--model"));
  assert.deepEqual(launches.map((args) => [args[args.indexOf("--max-budget-usd") + 1], args.find((arg) => arg.startsWith("--resume")) ?? null]), [["1", null], ["0.8", "--resume=spend-session"]]);
  const turns = engine.lines.filter((line) => line.event === "worker" && line.threadId === "k287-resume" && typeof line.costUSD === "number" && line.costUSD > 0);
  assert.deepEqual(turns.map((line) => Math.round(line.costUSD * 100) / 100), [0.4, 0.1]);
  assert.deepEqual((await call(url, "list_agents")).budget, { usd: 2, spent: 0.5, left: 1.5 });
  await engine.end();
});

test("a worker a limit or a lost connection stopped goes on by itself: at the session limit's reset while Settings has it, on the connection less and less often for an hour", () => {
  const now = 1_000_000_000;
  const stopped = { limit: null, error: null, retried: false, offline: null };
  const session = { ...stopped, limit: { resetsAt: now + 3_600_000, window: "five_hour" } };
  assert.deepEqual(goesOn(session, true, now), { on: "limit", at: now + 3_620_000 });
  assert.equal(goesOn(session, false, now), null);
  assert.equal(goesOn({ ...stopped, limit: { resetsAt: now + 86_400_000, window: "seven_day" } }, true, now), null);
  const lost = { ...stopped, error: "API Error: Connection error.", retried: true };
  assert.deepEqual(goesOn(lost, true, now), { on: "connection", at: now + 30_000 });
  assert.deepEqual(goesOn({ ...lost, offline: { since: now - 600_000, tries: 9 } }, false, now), { on: "connection", at: now + 600_000 });
  assert.equal(goesOn({ ...lost, offline: { since: now - 3_600_000, tries: 12 } }, true, now), null);
  assert.equal(goesOn({ ...stopped, error: "The file couldn't be read." }, true, now), null);
});
