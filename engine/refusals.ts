import { sshAgent } from "./sshagent.ts";
import { emit, overhear } from "./wire.ts";

// OriPass refusing to sign, told to the user once however many threads meet it (K-409). OriCode
// never talks to the agent, so all it knows is what the threads' own commands print: a shell
// command that runs git, ssh or their kin and fails saying the agent refused is a refusal, and a
// later one of the same kind by a thread refused meanwhile that succeeds, signing as it would, is
// the end of it. The first refusal of each thread is one `signing.refused`, and the end one
// `signing.works`. Kept in memory: a switch of the socket in Settings or a new engine forgets it.

/// What ssh and ssh-keygen print when the agent refuses, which git passes on.
export const refusal = "agent refused operation";

type Kind = "commit" | "remote";

/// git's verbs that write a commit or a tag, which sign one where the repository signs.
const committing = new Set(["commit", "tag", "merge", "rebase", "cherry-pick", "revert", "am"]);
/// git's verbs that reach a remote, which over ssh asks the agent.
const reaching = new Set(["push", "pull", "fetch", "clone", "ls-remote"]);
/// git and its verb, past the options before it, `-C path` and `-c key=value` among them.
const git = /\bgit((?:\s+-[Cc]\s+\S+|\s+--?[\w-]+(?:=\S+)?)*)\s+([\w-]+)/g;
const shells = /(?:^|[\s;&|(])(?:ssh|scp|sftp|rsync)(?=\s)|\bgh\s+(?:repo\s+(?:clone|sync|fork)|pr\s+checkout)\b/;
/// A command that signs some other way, or not at all, says nothing about the agent.
const optedOut = /--no-gpg-sign|gpgsign=false|gpg\.[\w.]+=|user\.signingkey=|IdentityAgent|SSH_AUTH_SOCK=|GIT_SSH_COMMAND=/i;

/// What a command may ask the agent for: a signature on a commit, or a way into a remote.
export function kindsOf(command: string): Kind[] {
  const kinds = new Set<Kind>();
  for (const [, , verb] of command.matchAll(git)) {
    if (committing.has(verb)) kinds.add("commit");
    if (reaching.has(verb)) kinds.add("remote");
  }
  if (shells.test(command)) kinds.add("remote");
  return [...kinds];
}

/// What a command that went through shows the agent gave. A reach to a remote shows it; of what
/// may sign only `git commit` always writes a commit, where a merge that fast-forwards, a rebase
/// with nothing to move and a tag with no message succeed signing nothing.
export function shownBy(command: string): Kind[] {
  const kinds = kindsOf(command).filter((kind) => kind === "remote");
  for (const [, , verb] of command.matchAll(git)) if (verb === "commit" && !command.includes("--dry-run")) return [...kinds, "commit"];
  return kinds;
}

/// The threads refused in this outage, each with what it was refused.
const refused = new Map<string, Set<Kind>>();
/// Shell calls that may ask the agent, until their results.
const calls = new Map<string, { thread: string; command: string; kinds: Kind[] }>();
/// A head's workers, whose refusals are their head's thread's.
const workers = new Map<string, string>();

/// A worker's session speaks for its head's thread while it runs, and for nobody once it's gone.
export function speaksFor(session: string, thread?: string): void {
  if (thread) workers.set(session, thread);
  else workers.delete(session);
}

/// The socket was switched in Settings: the outage is forgotten without a notice.
export function forget(): void {
  refused.clear();
}

/// A shell call's command: Claude Code's Bash by its name, every other agent's by its kind.
function commandOf(fields: Record<string, unknown>): string | undefined {
  if (fields.kind ? fields.kind !== "run" : fields.name !== "Bash") return undefined;
  const view = (fields.view ?? {}) as { command?: unknown };
  const input = (fields.input ?? {}) as { command?: unknown };
  const command = view.command ?? input.command;
  return typeof command === "string" ? command : undefined;
}

const said = new Set(["tool.use", "tool.result", "turn.done"]);

export function heard(name: string, fields: Record<string, unknown>): void {
  if (!said.has(name) || typeof fields.threadId !== "string") return;
  const key = `${fields.threadId}/${fields.toolUseId}`;
  switch (name) {
    case "tool.use": {
      const command = commandOf(fields);
      const kinds = command ? kindsOf(command) : [];
      if (command && kinds.length) calls.set(key, { thread: workers.get(fields.threadId) ?? fields.threadId, command, kinds });
      return;
    }
    case "turn.done":
      for (const [id, call] of calls) if (id.startsWith(`${fields.threadId}/`)) calls.delete(id);
      return;
  }
  const call = calls.get(key);
  if (!call) return;
  calls.delete(key);
  // A command sent to the background says here only where its output goes.
  if (fields.background) return;
  const failed = fields.isError === true || (typeof fields.exitCode === "number" && fields.exitCode !== 0);
  if (failed) {
    // A command that prints the words itself, a grep of a log say, refuses nothing; nor does an
    // agent the engine isn't handing out, asked only once the words are there.
    if (typeof fields.content !== "string" || !fields.content.includes(refusal) || call.command.includes(refusal) || !sshAgent().SSH_AUTH_SOCK) return;
    const kinds = refused.get(call.thread);
    if (kinds) for (const kind of call.kinds) kinds.add(kind);
    else {
      refused.set(call.thread, new Set(call.kinds));
      emit({ event: "signing.refused", threadId: call.thread });
    }
    return;
  }
  const kinds = refused.get(call.thread);
  if (!kinds || optedOut.test(call.command) || !shownBy(call.command).some((kind) => kinds.has(kind))) return;
  refused.clear();
  emit({ event: "signing.works" });
}

overhear(heard);
