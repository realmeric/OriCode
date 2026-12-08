// OriPass refusing to sign (K-409), read out of the threads' own commands: OpenSSH's ssh-agent on
// a scratch socket holds a key that needs confirming with an askpass that always says no, so git
// prints what it prints when OriPass refuses, and the events a session would send are faked
// around it.
import { spawn, execFileSync, spawnSync, type ChildProcess } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, afterEach, before, test } from "node:test";
import assert from "node:assert/strict";
import { forget, heard, kindsOf, refusal, speaksFor } from "../refusals.ts";
import { useSshAgent } from "../sshagent.ts";

// /tmp and not the long per-user folder: a socket's path has about a hundred characters.
const folder = mkdtempSync("/tmp/oricode-refused-");
const socket = join(folder, "agent.sock");
const key = join(folder, "key");
const repo = join(folder, "repo");
let agent: ChildProcess;
/// What `git commit` printed when the agent refused its signature.
let printed: string;

before(async () => {
  execFileSync("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "throwaway", "-f", key]);
  const no = join(folder, "no");
  writeFileSync(no, "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  agent = spawn("ssh-agent", ["-D", "-a", socket], { stdio: "ignore", env: { ...process.env, SSH_ASKPASS: no, SSH_ASKPASS_REQUIRE: "force", DISPLAY: ":0" } });
  while (!existsSync(socket)) await new Promise((done) => setTimeout(done, 10));
  execFileSync("ssh-add", ["-q", "-c", key], { env: { ...process.env, SSH_AUTH_SOCK: socket }, stdio: "ignore" });
  const env = { ...process.env, SSH_AUTH_SOCK: socket, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" };
  const config = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "gpg.format=ssh", "-c", `user.signingkey=${key}.pub`, "-c", "commit.gpgsign=true"];
  execFileSync("git", ["init", "-q", repo], { env });
  const commit = spawnSync("git", [...config, "commit", "-q", "--allow-empty", "-m", "signed"], { cwd: repo, env, encoding: "utf8" });
  assert.notEqual(commit.status, 0);
  printed = `Exit code ${commit.status}\n${commit.stderr}`;
});

after(() => {
  useSshAgent();
  agent.kill();
  rmSync(folder, { recursive: true, force: true });
});

afterEach(() => forget());

/// The signing events the engine writes while `run` goes.
function told(run: () => void): unknown[] {
  const write = process.stdout.write;
  const lines: string[] = [];
  process.stdout.write = ((chunk: string) => (lines.push(chunk), true)) as typeof process.stdout.write;
  try {
    run();
  } finally {
    process.stdout.write = write;
  }
  return lines.map((line) => JSON.parse(line)).filter((message) => String(message.event).startsWith("signing."));
}

let calls = 0;

/// A shell call of Claude Code's Bash, and what came back.
function bash(thread: string, command: string, content: string, isError: boolean, more: Record<string, unknown> = {}): void {
  const toolUseId = `c${++calls}`;
  heard("tool.use", { threadId: thread, toolUseId, name: "Bash", input: { command } });
  heard("tool.result", { threadId: thread, toolUseId, content, isError, ...more });
}

/// The same of an agent that names a call's kind and sends a command's exit code: Codex, Cursor, OpenCode.
function run(thread: string, command: string, content: string, exitCode: number): void {
  const toolUseId = `c${++calls}`;
  heard("tool.use", { threadId: thread, toolUseId, name: "Shell", input: { command: ["bash", "-lc", command] }, kind: "run", view: { command } });
  heard("tool.result", { threadId: thread, toolUseId, content, isError: exitCode !== 0, exitCode });
}

test("git says the agent refused, which is what OriPass's refusal looks like to a thread", () => {
  assert.ok(printed.includes(refusal), printed);
});

test("what a command may ask the agent for", () => {
  assert.deepEqual(kindsOf("git add -A && git commit -m x"), ["commit"]);
  assert.deepEqual(kindsOf("git -C /w -c commit.gpgsign=false commit -m x && git push"), ["commit", "remote"]);
  assert.deepEqual(kindsOf("ssh mac.local uptime"), ["remote"]);
  assert.deepEqual(kindsOf("rsync -a out/ host:/srv"), ["remote"]);
  assert.deepEqual(kindsOf("gh repo clone o/r"), ["remote"]);
  assert.deepEqual(kindsOf("git log --grep commit"), []);
  assert.deepEqual(kindsOf("ssh-add -l; ssh-keygen -Y sign"), []);
  assert.deepEqual(kindsOf("cat notes.txt"), []);
});

test("one notice a thread, the first time it's refused, and one when signing works again", () => {
  useSshAgent(socket);
  speaksFor("worker-1", "head");
  try {
    assert.deepEqual(told(() => bash("build", "git commit -m x", printed, true)), [{ event: "signing.refused", threadId: "build" }]);
    assert.deepEqual(told(() => bash("build", "git commit -m x", printed, true)), []);
    assert.deepEqual(told(() => run("tests", "git push origin main", `ERROR: ${refusal}\nfatal: Could not read from remote repository.`, 128)), [{ event: "signing.refused", threadId: "tests" }]);
    // A head's worker is its head's thread.
    assert.deepEqual(told(() => bash("worker-1", "git commit -m w", printed, true)), [{ event: "signing.refused", threadId: "head" }]);
    // Not the end: a thread never refused, a commit that signs nothing, a push for a thread
    // refused on a commit, a merge that fast-forwarded and a tag with no message, which sign
    // nothing either, a commit that went to the background, a commit that failed otherwise.
    const notYet = told(() => {
      bash("other", "git commit -m o", "[main 1a2b3c4] o", false);
      bash("build", "git -c commit.gpgsign=false commit -m x", "[main 1a2b3c4] x", false);
      bash("build", "git commit --no-gpg-sign -m x", "[main 1a2b3c4] x", false);
      bash("build", "git push", "Everything up-to-date", false);
      bash("build", "git merge --ff-only topic", "Updating 1a2b3c4..5d6e7f8\nFast-forward", false);
      bash("build", "git tag v1 && git commit --dry-run", "", false);
      bash("build", "git commit -m x", "Command running in background with ID: b1. Output is being written to: /tmp/b1.output", false, { background: true });
      bash("build", "git commit -m x", "nothing to commit, working tree clean", true);
    });
    assert.deepEqual(notYet, []);
    assert.deepEqual(told(() => bash("build", "git commit -m x", "[main 1a2b3c4] x", false)), [{ event: "signing.works" }]);
    assert.deepEqual(told(() => bash("build", "git commit -m y", "[main 5d6e7f8] y", false)), []);
  } finally {
    speaksFor("worker-1");
  }
});

test("what only reads the words, or runs with no agent handed out, isn't a refusal", () => {
  useSshAgent(socket);
  const read = `c${++calls}`;
  const quiet = told(() => {
    bash("reader", `grep -n "${refusal}" docs/report.md`, `116:"${refusal}"`, true);
    bash("reader", "cat transcript.jsonl | head", printed, true);
    bash("reader", "git log -1", printed, false);
    heard("tool.use", { threadId: "reader", toolUseId: read, name: "Read", input: { file_path: "/w/log.txt" } });
    heard("tool.result", { threadId: "reader", toolUseId: read, content: printed, isError: true });
    run("reader", "git push", printed, 0);
    useSshAgent();
    bash("reader", "git commit -m x", printed, true);
    useSshAgent(join(folder, "nothing.sock"));
    bash("reader", "git commit -m x", printed, true);
  });
  assert.deepEqual(quiet, []);
});

test("a switch of the socket forgets the outage without a notice", () => {
  useSshAgent(socket);
  assert.equal(told(() => bash("build", "git commit -m x", printed, true)).length, 1);
  forget();
  assert.deepEqual(told(() => bash("build", "git commit -m x", "[main 1a2b3c4] x", false)), []);
  assert.deepEqual(told(() => bash("build", "git commit -m x", printed, true)), [{ event: "signing.refused", threadId: "build" }]);
});
