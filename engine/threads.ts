import { randomUUID } from "node:crypto";
import { notAnswered, UserAsk } from "./asking.ts";
import { emit, event } from "./wire.ts";

// The tools an agent has for the user's threads, served beside a head's worker tools from the
// same MCP server (rays.ts). The app keeps the threads, so a call that makes, sends to, waits on
// or stops one goes to it as an event carrying a request id and waits for its `app.reply`; a
// suggestion makes nothing, and is an event alone. What a thread may know of the others it reads:
// the app answers a listing or a transcript from the events it has stored. An agent does to
// threads what the user can, and the app keeps a ceiling on how many work at once. Nothing here
// keeps a thread or polls one: a wait is answered by the app when the thread's turn ends.

const reason = { type: "string", description: "Why, in one line the user reads in both threads' transcripts." };
const thread = { type: "string", description: "The thread's id, from list_threads or open_thread's answer." };

export const openThread = {
  name: "open_thread",
  description:
    "Open another of the user's threads and send it its first message, when you judge the work wants it: a part that edits files while another part does, a long part, one the user should watch, write to or answer on its own, work in another of their projects, or something to look into while you carry on. A part that only reads, searches or checks costs far less as your own subagent, where you have one. " +
    "It runs on your agent and model unless you name others, in a permission mode no looser than yours, and can open threads of its own. wait_thread gives you its reply, message_thread sends it more, stop_thread stops it. " +
    "Returns its id and its name, which you tell the user. When as many threads work as the user allows at once it's made all the same and answers `queued`: it starts when a thread stops working, in turn, and wait_thread waits for it.",
  inputSchema: {
    type: "object",
    properties: {
      title: { type: "string", description: "A few words for the user's list: Write primes.py and run it." },
      message: { type: "string", description: "For someone who hasn't seen this conversation: what to do, where, and what to say when it's done." },
      reason,
      agent: { type: "string", description: "Another agent's id, such as claude or codex." },
      model: { type: "string", description: "A model id of that agent's; its first when another agent is named." },
      folder: { type: "string", description: "Another of the user's projects, by its full path." },
      worktree: { type: "boolean", description: "Its own branch in a git worktree, so its edits can't run into yours." },
      task: { type: "string", description: "A task of the plan that waits on nothing undone, T2: the thread takes it as it opens." },
      mode: { type: "string", description: "A mode tighter than yours: plan, default (Ask), acceptEdits or auto." },
    },
    required: ["title", "message", "reason"],
  },
};

export const messageThread = {
  name: "message_thread",
  description:
    "Send a message to another of the user's threads, as the user would from its composer: an idle one starts a turn on it, a working one takes it at its next step, or refuses it where its agent can't, so wait_thread and send again. " +
    "It's told the message is from you and answers in its own transcript, which wait_thread gives you. " +
    "Refused, with why, for a thread in a looser permission mode than yours. One that would start a turn past the number the user allows at once answers `queued`, and the turn starts when a thread stops working, in turn; wait_thread waits for it.",
  inputSchema: {
    type: "object",
    properties: {
      thread,
      text: { type: "string", description: "The message, written for a reader who hasn't seen your conversation." },
      reason,
    },
    required: ["thread", "text", "reason"],
  },
};

/// What each tool says of asks depends on Threads answer first in Settings › Agents (K-403): off, a
/// thread's asks go to the user, wait_thread says so, and answer_ask isn't listed; on, they come
/// to the thread that set it going first.
export const waitThread = (answersFirst: boolean) => ({
  name: "wait_thread",
  description:
    "Wait up to five minutes for a thread to stop working, its turn over, any command or subagent it left running ended and any thread it set going done, and get its last reply, a long one cut with the `message` read_thread takes for the rest. One not working answers at once; one still working comes back with its state and what it still runs, so call again; one waiting on the user's answer says so. " +
    (answersFirst
      ? "An ask from a thread you set going comes back at once in `asks`, whichever thread you wait on: answer it with answer_ask, then wait again. One you haven't read in a wait within 30 seconds, or answered within two minutes of reading it, goes up without you, so keep waiting while they work. "
      : "An ask from a thread you set going is the user's to answer, not yours. ") +
    "`sameFiles` names up to ten files another working thread edited too, and `sameFilesMore` counts the rest: merging both will meet them.",
  inputSchema: {
    type: "object",
    properties: { thread },
    required: ["thread"],
  },
  annotations: { readOnlyHint: true },
});

export const answerAsk = {
  name: "answer_ask",
  description:
    "Answer an ask that wait_thread gave you in `asks`, from a thread you set going. " +
    "`allow` runs the call, and takes only what your own permission mode would have done without asking the user (`youMayAllow` says which): on Accept edits or Auto an edit in your folder or the thread's, on Don't ask anything, on Ask or Plan nothing. `deny` refuses it, and the thread is told your reason. `answer` answers its question with `answers`. " +
    "`pass` sends it up, to the thread that set yours going while its turn runs and otherwise to the user: pass what your mode can't allow and what you aren't sure the user would want. " +
    "Both transcripts show each answer. An ask still with you when your turn ends goes up by itself.",
  inputSchema: {
    type: "object",
    properties: {
      ask: { type: "string", description: "The ask's id, from wait_thread's `asks`." },
      answer: { type: "string", enum: ["allow", "deny", "answer", "pass"], description: "What you do with it." },
      answers: {
        type: "object",
        additionalProperties: { type: "string" },
        description: "Each question's text to its answer: an option's label or your own words.",
      },
      reason,
    },
    required: ["ask", "answer", "reason"],
  },
};

export const stopThread = {
  name: "stop_thread",
  description:
    "Stop a working thread's turn, as the user's Stop button would. What it had waiting goes back to its composer, and a message starts it again.",
  inputSchema: {
    type: "object",
    properties: { thread, reason },
    required: ["thread", "reason"],
  },
};

export const mergeThread = {
  name: "merge_thread",
  description:
    "Once its turn has ended, bring the work of a thread you opened with a worktree into your folder: what's uncommitted there is committed to its branch and merged, arriving uncommitted beside your edits for the user to review. Once nothing is left unmerged its worktree and branch go, and it works in your folder. " +
    "On a conflict the merge stays open, each file's hunks marked as git marks them: settle them in the files, or ask the user which side where you can't tell, then call finish_merge, or finish_merge with undo. A merge still open when your turn ends is undone. " +
    "With keep_commits, its commits come into your folder's branch as they are, signatures and all, by fast-forward when they grow from your HEAD and by a merge commit otherwise, and the answer names each. It refuses, and nothing changes, when the thread left work uncommitted, your own edits are where its commits write, or they conflict, and says what to do instead.",
  inputSchema: {
    type: "object",
    properties: {
      thread,
      keep_commits: { type: "boolean", description: "Bring its commits in as they are instead of its work uncommitted. False when left out." },
    },
    required: ["thread"],
  },
};

export const finishMerge = {
  name: "finish_merge",
  description:
    "Finish the merge merge_thread or merge_worker left open on a conflict, once no conflict's markers are left in its files and a side is kept for each conflict git couldn't mark; or with undo, take it back, every file it wrote put back as it was before the merge.",
  inputSchema: {
    type: "object",
    properties: {
      undo: { type: "boolean", description: "Take the merge back instead of finishing it." },
      keep: {
        type: "object",
        additionalProperties: { type: "string", enum: ["folder", "branch"] },
        description: "For each conflict git couldn't mark, a file one side deleted or a binary one, by its path: \"folder\" keeps your folder's side as it was before the merge, \"branch\" the merged thread's, the file removed where that side has none.",
      },
    },
  },
};

/// A tool Claude Code lists from the first turn. The rest of the server's wait behind its tool
/// search, named in `reach` and `seeing`, since every listed tool's schema is in each request
/// (K-382: the 34 of them, always loaded, were about 8,000 tokens of every thread's first call).
export function loaded<T extends object>(tool: T): T & { _meta: Record<string, boolean> } {
  return { ...tool, _meta: { "anthropic/alwaysLoad": true } };
}

/// Threads one turn may suggest: the tool is the agent's to offer unasked, and a reply with a row
/// of chips under it is one nobody reads.
export const mostSuggested = 2;

export const suggestThread = {
  name: "suggest_thread",
  description:
    "Offer the user a thread for something real you saw yourself, in the files or the output, outside what they asked for: a bug seen in passing, a stale doc, a test already failing. " +
    "Nothing starts. Your title becomes a button under your reply that opens a new thread with your prompt in its field, unsent. " +
    `Most replies suggest nothing. Never for a part of the task, a next step in it or a general improvement, and ${mostSuggested} a turn at most. Say in a few words of your reply what you noticed.`,
  inputSchema: {
    type: "object",
    properties: {
      title: { type: "string", description: "A few words for the button, naming the work: Fix the off-by-one in paginate()." },
      prompt: { type: "string", description: "For someone who hasn't seen this conversation: what you saw, in which file and line, and what to do about it." },
    },
    required: ["title", "prompt"],
  },
};

export const listThreads = {
  name: "list_threads",
  description:
    "List this project's threads, latest first and forty a call (`more` says how many are left, `skip` passes over some): each one's id, name, agent, whether it is working, waiting on the user or idle, when it was last active and the files it edited last. " +
    "`edited` finds the threads whose own edits touched a file, over their whole history; an edit is an edit tool's, not a shell command's. `named` finds them by name. " +
    "A row with `kind` is an agent under a thread, a workflow's agent, a subagent or a worker, not a thread of the user's. It reads and starts nothing.",
  inputSchema: {
    type: "object",
    properties: {
      edited: { type: "string", description: "A file's name or path: Drawer.swift or App/Drawer.swift." },
      named: { type: "string", description: "Words of the name, in any case." },
      skip: { type: "number", description: "40 for the second forty." },
    },
  },
  annotations: { readOnlyHint: true },
};

export const readThread = {
  name: "read_thread",
  description:
    "Read a thread's transcript, its latest part: what the user said, what the agent answered, each message with its number, and each tool call as a line, oldest first, up to about 12,000 characters with long messages cut. Pass `before` back for the part ahead of it, or a message's number as `message` for that one whole. " +
    "The thread isn't told. Read only what the user's question needs.",
  inputSchema: {
    type: "object",
    properties: {
      thread: { type: "string", description: "The thread's id, from list_threads or from open_thread's answer." },
      before: { type: "number", description: "The `before` of an earlier answer." },
      message: { type: "number", description: "A message's number, the 14 of `Assistant #14`: that message alone, a long one in parts." },
      from: { type: "number", description: "With `message`: where its next part starts, as `next` says." },
    },
    required: ["thread"],
  },
  annotations: { readOnlyHint: true },
};

const lock = { type: "string", description: "The lock's name, any words up to 200 characters, the same in every thread that shares the thing: ios-simulator, emulator-5554, living-room-tv." };

/// A lock is the app's to keep, in one table for every project's threads, since the app is what
/// hears a thread stop working (K-408). A claim on a held lock waits as wait_thread does.
export const claimLock = {
  name: "claim_lock",
  description:
    "Claim a named lock for exclusive use of something only one thread can use at a time, a simulator, an emulator or its port, a device, a television, so threads in every project take turns with it instead of running into each other. Claim it before you use the thing, and release it with release_lock once you're done. " +
    "Any name is a lock, and the same name is the same lock for every thread, so use the one the user or your brief gives. A free lock is yours at once, and one this thread holds already says so. A held one waits its turn, first come first, and answers the moment it comes to you; after five minutes it answers with who holds it, their thread, id and project, and since when, so call again to wait longer, keeping your place in line, or do something else " +
    "It's this thread's, a subagent's claim included, until you release it, or OriCode does when this thread stops working, is stopped, archived or deleted, or OriCode quits. You may hold several, but whoever holds the one you wait for may be waiting for one of yours: told after five minutes that it's still held, release yours before you wait again.",
  inputSchema: {
    type: "object",
    properties: { lock },
    required: ["lock"],
  },
};

export const releaseLock = {
  name: "release_lock",
  description:
    "Release a lock this thread took with claim_lock, once you're done with the simulator, emulator, port or device it stands for: the thread that has waited longest for it gets it at once, and the answer names it in `next`. " +
    "A lock this thread doesn't hold stays as it is, and the error says who holds it.",
  inputSchema: {
    type: "object",
    properties: { lock },
    required: ["lock"],
  },
};

/// What every session with the tools is told of suggest_thread, where its agent has somewhere to
/// hear it. The description alone wasn't enough: an agent said in its reply what it had seen and
/// left the tool uncalled, so this ties the call to that sentence.
export const suggesting =
  "When your reply is about to tell the user of a problem you saw and left alone because it is outside what they asked for, a bug seen in passing, a doc gone stale, a test that was already failing, call suggest_thread for it before you end the turn, one of the oricode MCP server's tools. " +
  "It starts nothing: it puts a button under your reply that opens a new thread with the prompt you wrote, unsent. Never call it for a part of the task, a next step in it or a general improvement. Most replies call for none.";

/// The first half of `opening`: parts that don't depend on each other go to subagents, and to
/// threads when they edit beside each other, run long or are the user's to watch. A head that
/// chooses its models is told to give them to workers instead (rays.ts's `choosing`).
export const parts =
  "In OriCode you work as a lead, not alone. When what you're asked has two or more parts that don't depend on each other, don't do them one after another yourself. A part that only reads, searches, checks or drafts goes to a subagent of your own, with your Agent tool where you have one: it costs far less than a thread, which loads a whole session of its own, and OriCode shows it under your thread while it works. A part gets a thread, opened with open_thread, when it edits files while another part does, when it is long, or when the user should be able to watch it, write to it or answer it on its own. Once your threads are going you may end your turn: OriCode wakes you with one message when threads you opened stop working, get stuck or wait on the user, with what each replied, and you bring their replies together then. wait_thread is for when you have nothing else to do and want one answer now. Two scripts that don't use each other are two parts, and so are a fix and an unrelated change to the docs. A thread that edits files while another does gets a worktree of its own with open_thread's `worktree`, and once its turn is done you bring its work into your folder with merge_thread. Only a task that is one part, or a question, you do yourself. When parts that need threads wait on others, don't open their threads yourself: write every part as a task of the project's plan with add_tasks and `run`, each with what it waits on, its first message and a worktree when it edits files while another does. OriCode starts each as a thread under you once what it waits on is done and merged; wait for them with wait_plan, bring each one's work into your folder with merge_thread as it comes back, and once wait_plan says planDone, bring their results together. ";

/// The second half: what the tools do to the user's threads, which every session with them hears.
/// What each thread tool does its own description says; this keeps what no one tool can: who
/// decides, what goes to the user, and where the tools that load only when needed are (K-382).
export const reaching = (answersFirst: boolean) =>
  "Those tools are the oricode MCP server's, and with them you do to the user's other threads what the user can. You decide when to use them. " +
  "Each open, message and stop takes a one-line reason, which both threads show the user. " +
  (answersFirst
    ? "What a thread you set going asks comes to you before the user, in wait_thread's answer: allow what your own mode would allow, answer its questions from what you know, deny what shouldn't happen, and pass up what your mode can't allow or you aren't sure of, each with answer_ask and a reason. "
    : "What a thread you set going asks goes to the user, not to you, and it waits on them: wait_thread says so, and once your turn is over OriCode wakes you if it still waits after a minute. Don't wait in wait_thread for an ask to come to you. ") +
  "Ask the user first only where you aren't sure they'd want it. What the user doesn't want you to do with threads is written in the project's CLAUDE.md or AGENTS.md: keep to it. " +
  "The same server has tools that load only when you need them, which your tool search finds by name where they aren't among yours yet: read_plan, claim_task and update_task for the plan, finish_merge, and what the user does from OriCode's menus, ⌘K and Settings, named as those name it, each with a one-line reason the user reads: rename_thread, archive_thread, restore_thread, delete_thread, pin_thread, open_beside, close_other_side, show, change_thread, change_setting, add_project and run_command, and read_oricode, which takes none. To have the user look at something, point at it: show the review on the file, show the file, or open_beside the thread. What loosens what guards the user is theirs to allow, and OriCode asks them; tightening is yours. " +
  "For something only one thread can use at a time, a simulator, an emulator's port, a device, claim_lock takes a lock by name across every project's threads, waiting its turn while another holds it, and release_lock gives it back; your tool search finds both.";

/// What every session with the tools is told of them, where its agent has somewhere to hear it:
/// that it decides, asks where it isn't sure, and keeps to the project's instruction file. `opening`
/// is it with Threads answer first off, `openingAnswerFirst` with it on.
export const opening = `${parts}${reaching(false)}`;
export const openingAnswerFirst = `${parts}${reaching(true)}`;

/// What goes ahead of each message to a thread on an agent other than Claude Code, since Codex
/// weighed `opening` below its own habit of doing every part itself: told only in its developer
/// instructions it gave a two-part task threads in 6 runs of 21, and with this line in 3 of 3.
export const leading = "[OriCode] Parts of this message that don't depend on each other each go to a thread of their own, opened with open_thread, before you start on any of them.";

/// `leading` for a head that chooses its models, whose parts go to workers, and which moves its own
/// level, with where it stands. Claude Code hears it too: told only in its system prompt, Sonnet at
/// low did a three-part task alone and never moved.
export function choosingLead(model: string | undefined, level: string | undefined, budget = false): string {
  const fan = budget
    ? "Parts of this message that don't depend on each other each go to a worker of their own, started with start_worker on whichever ready agent's model suits that part and at the level it needs, before you start on any of them."
    : "When this message has parts, each goes to a thread of its own before you start on any of them: write every part as a task of the plan with add_tasks and `run`, with what it waits on, on whichever ready agent's model suits it at the level it needs, then wait_plan and merge_thread as each comes back.";
  return `[OriCode] You choose who works on this and how hard; you're on ${model ?? "the default model"} at ${level ?? "its default level"}. ${fan} Before a part you do yourself that needs judgment, a review, a design or a hard fix, first call change_my_model to move up to high or above unless you're there, and move back down once it's done.`;
}

/// A message one thread sends another goes ahead of the text with who sent it, so the thread can
/// answer it, and the transcript shows the text alone.
export function fromThread({ id, title }: { id: string; title: string }): string {
  return `[From another thread] The thread "${title}" (id ${id}) sent you this through OriCode. Answer it here as you would the user: it reads your reply with wait_thread, and can message you again.`;
}

/// How long a wait_thread waits for a turn to end before it answers that the thread still works.
export const longestTurnWait = 300_000;

/// The app has this long to answer, which for a thread in a new worktree takes in git's work.
const longestAsk = 30_000;

/// The app didn't answer in time. What was asked of it may still happen.
export class Unanswered extends Error {}

const asked = new Map<string, { done: (result: unknown) => void; fail: (error: Error) => void; timer: NodeJS.Timeout }>();

/// Asks the app for something only it can do for a thread, and waits for its `app.reply`.
export function askApp(name: string, fields: Record<string, unknown>, within = longestAsk): Promise<unknown> {
  const requestId = randomUUID();
  return new Promise((done, fail) => {
    const timer = setTimeout(() => {
      asked.delete(requestId);
      fail(new Unanswered("OriCode hasn't answered yet. What you asked for may still happen, so don't ask again: tell the user to look for it."));
    }, within);
    asked.set(requestId, { done, fail, timer });
    emit({ event: name, requestId, ...fields });
  });
}

export function appReplied({ requestId, result, error }: { requestId: string; result?: unknown; error?: string }): void {
  const waiting = asked.get(requestId);
  if (!waiting) throw new Error("Nothing is waiting on that reply.");
  asked.delete(requestId);
  clearTimeout(waiting.timer);
  if (error) waiting.fail(new Error(error));
  else waiting.done(result ?? {});
}

// What the user does from OriCode's menus, ⌘K and Settings, as tools named the way those name it
// (K-303). Each goes to the app as one `oricode.act` event with the tool's name and arguments, and
// the app does it as the menu would, with a quiet line in the asking thread. What would loosen what
// guards the user, a looser permission mode, a higher budget or ceiling, a command run where the
// thread's mode would ask, the app answers with the change instead, for the user to allow: the
// engine asks them in the thread, and only their Allow sends the act again with `allowed`.
// Tightening is the agent's own call. No tool reads or sets a login or an API key.

const optionalThread = { type: "string", description: "The thread's id, from list_threads. This thread when left out." };

export const menuTools = [
  {
    name: "rename_thread",
    description: "Rename a thread, as Rename Thread… does. The name is what the user sees in their list.",
    inputSchema: { type: "object", properties: { thread: optionalThread, title: { type: "string", description: "The new name, a few words." }, reason }, required: ["title", "reason"] },
  },
  {
    name: "archive_thread",
    description:
      "Archive a thread, as Archive Thread does: it leaves the list and keeps everything, its transcript, its session and its worktree, and the threads it opened go with it. A thread at work, or with threads under it at work, is stopped first with stop_thread. restore_thread brings it back.",
    inputSchema: { type: "object", properties: { thread, reason }, required: ["thread", "reason"] },
  },
  {
    name: "restore_thread",
    description: "Bring an archived thread back into the list, as Restore Thread does, with the threads archived with it.",
    inputSchema: { type: "object", properties: { thread, reason }, required: ["thread", "reason"] },
  },
  {
    name: "delete_thread",
    description:
      "Ask the user to delete a thread, as Delete Thread… does: OriCode puts its own confirmation in front of them, with what removing its worktree would lose, and the thread goes only if they confirm. The answer says they were asked, not that it's gone.",
    inputSchema: { type: "object", properties: { thread, reason }, required: ["thread", "reason"] },
  },
  {
    name: "pin_thread",
    description: "Pin a thread at the top of the list, or unpin it, as Pin Thread and Unpin Thread do.",
    inputSchema: { type: "object", properties: { thread: optionalThread, pinned: { type: "boolean", description: "true pins it, false unpins it." }, reason }, required: ["pinned", "reason"] },
  },
  {
    name: "open_beside",
    description:
      "Put a thread beside the one the user has open, as Open Beside… does, so they watch it while they write in theirs. The keyboard stays where it is. It's how to show the user a thread.",
    inputSchema: { type: "object", properties: { thread, reason }, required: ["thread", "reason"] },
  },
  {
    name: "close_other_side",
    description: "Take the thread beside the open one out of the window, as Close Other Side does. It goes on with whatever it was doing.",
    inputSchema: { type: "object", properties: { reason }, required: ["reason"] },
  },
  {
    name: "show",
    description:
      "Bring something up in front of the user, as its menu item would, so \"look at this\" points at the thing itself. `review`: Review Changes, landing on `path` at `line` when given; it shows the changes of the thread the user has open, so this thread must be that one. `file`: a file in the viewer, from this thread's folder, at `line`. `everything_running`: Show Everything Running (⌘⇧I), every thread and plan at work. `heads`: Show Heads, the open thread's head and workers. `threads`: Show Threads, the list. `settings`: Settings, on `pane`. `shortcuts`: Keyboard Shortcuts.",
    inputSchema: {
      type: "object",
      properties: {
        what: { type: "string", enum: ["review", "file", "everything_running", "heads", "threads", "settings", "shortcuts"] },
        path: { type: "string", description: "For review or file: the file, relative to this thread's folder or in full." },
        line: { type: "number", description: "For review or file: the line to land on." },
        pane: { type: "string", enum: ["general", "agents", "mcp", "conversation", "sourceControl", "archive", "activity", "notifications", "actions", "shortcuts", "about"], description: "For settings: which pane." },
        reason,
      },
      required: ["what", "reason"],
    },
  },
  {
    name: "change_thread",
    description:
      "Change what the Thread menu sets for a thread: its model, effort, fast mode, Workflows and permission mode, each held from its next message. A model is one of the thread's own agent's; a thread on another agent is open_thread's. " +
      "A tighter permission mode is yours to set. A looser one, on this thread or another, is the user's: OriCode asks them in this thread and the call waits up to a minute for their answer. With none by then it says so and you go on: the answer reaches you when it comes, and an Allow makes the change then. If they say no, don't ask again this turn.",
    inputSchema: {
      type: "object",
      properties: {
        thread: optionalThread,
        model: { type: "string", description: "A model of the thread's agent, by its id." },
        effort: { type: "string", description: "One of the model's levels, or default." },
        fast_mode: { type: "boolean" },
        workflows: { type: "boolean" },
        permission_mode: { type: "string", description: "plan, default (Ask), acceptEdits, auto or bypassPermissions (Don't ask), among the agent's own." },
        reason,
      },
      required: ["reason"],
    },
  },
  {
    name: "change_setting",
    description:
      "Change one of OriCode's Settings, by the name read_oricode lists it under. One that loosens what guards the user, a higher Spend per thread or none, more Threads working at once, Threads answer first on, a looser permission mode for new threads, is theirs: OriCode asks them in this thread and the call waits up to a minute for their answer, then says it's still asked and the answer reaches you when it comes. Tightening one is yours. " +
      "Logins, API keys, an agent's CLI, MCP servers, shortcuts, actions, the SSH agent and seeing and using the Mac aren't here: those the user changes in Settings.",
    inputSchema: {
      type: "object",
      properties: {
        setting: { type: "string", description: "The setting's name from read_oricode's `settings`, such as threads_working_at_once." },
        value: { description: "Its new value, of the kind read_oricode shows: true or false, a number or a word. For keep_heads_off, {\"model\": \"codex/gpt-5.5\", \"off\": true}; for agent_on, {\"agent\": \"codex\", \"on\": false}." },
        reason,
      },
      required: ["setting", "value", "reason"],
    },
  },
  {
    name: "add_project",
    description: "Add a folder on this Mac to the user's projects, as Add Project… does, without moving the user off the thread they have open. A folder that's already one stays as it is.",
    inputSchema: { type: "object", properties: { folder: { type: "string", description: "The folder's full path." }, reason }, required: ["folder", "reason"] },
  },
  {
    name: "run_command",
    description:
      "Run a command in a terminal block in this thread, as ⌘K's Run a command… does, for something the user should watch run: a dev server, a log, a long build. It runs in this thread's folder on its own, and its output reaches you with the user's next message; your own shell is still the way for output you need now. " +
      "Where this thread's permission mode would ask before a command, OriCode asks the user in this thread first and the call waits up to a minute for them, then says it's still asked; an Allow that comes later runs the command then, and you hear of it.",
    inputSchema: { type: "object", properties: { command: { type: "string", description: "One shell line." }, reason }, required: ["command", "reason"] },
  },
  {
    name: "read_oricode",
    description:
      "Read what OriCode shows and how it's set: the thread open and the one beside it, whether the list, the review, a file, Everything Running or Heads is up, and every setting change_setting takes, with its value. It reads and changes nothing.",
    inputSchema: { type: "object", properties: {} },
    annotations: { readOnlyHint: true },
  },
];

export const menuToolNames = new Set(menuTools.map((tool) => tool.name));

/// A menu tool's act the user allows first: the app answers with `change`, the engine asks the user
/// in the thread with an Allow and a Deny, as a Mac ask is, and an Allow sends the act again. The
/// call waits a minute for the answer (asking.ts); one that comes later does the act then and is
/// told to the thread.
export class UserAsks {
  /// What each change asked about still comes to, by its sentence: the same call made again while
  /// the card is up gets it and puts up no second card.
  private asking = new Map<string, Promise<unknown>>();
  private waiting = new Set<UserAsk>();
  private threadId: string;

  constructor(threadId: string) {
    this.threadId = threadId;
  }

  async act(name: string, args: Record<string, unknown>): Promise<unknown> {
    const reason = String(args.reason ?? "").trim();
    const acts = menuTools.find((tool) => tool.name === name)?.inputSchema.required?.includes("reason");
    if (!reason && acts) throw new Error("Say why in `reason`, one line the user reads.");
    const first = (await this.send(name, args, false)) as { change?: string };
    if (typeof first?.change !== "string") return first;
    const change = first.change;
    return await (this.asking.get(change) ?? this.ask(name, args, change, reason));
  }

  /// The turn ended: a call still waiting went with it, and its answer is told to the thread.
  turnEnded(): void {
    for (const ask of this.waiting) ask.callGone();
  }

  /// Stop, or the thread closing: the cards go, and nothing they asked is done.
  takeBack(): void {
    for (const ask of this.waiting) ask.takeBack();
  }

  private async send(tool: string, args: Record<string, unknown>, allowed: boolean): Promise<unknown> {
    try {
      return await askApp("oricode.act", { threadId: this.threadId, tool, args, ...(allowed ? { allowed: true } : {}) });
    } catch (error) {
      if (error instanceof Unanswered) throw new Error("OriCode took too long to answer. It may have done it, so read_oricode or list_threads before you try again.");
      throw error;
    }
  }

  private ask(name: string, args: Record<string, unknown>, change: string, reason: string): Promise<unknown> {
    const ask = new UserAsk(this.threadId, "OriCode", { change, reason }, "allow_once", (allow) => this.late(name, args, change, allow));
    this.waiting.add(ask);
    void ask.answered.then(() => {
      this.waiting.delete(ask);
      if (this.asking.get(change) === asked) this.asking.delete(change);
    });
    const asked = ask.inTime.then(async (answer) => {
      if (answer === "late") return notAnswered(`to allow this: ${change}`);
      if (!answer) throw new Error(`The user didn't allow it: ${change}. Don't ask again in this turn unless they tell you to.`);
      return await this.send(name, args, true);
    });
    this.asking.set(change, asked);
    return asked;
  }

  /// An answer that came after the call went on: an Allow does the act now, as the card said.
  private async late(name: string, args: Record<string, unknown>, change: string, allow: boolean): Promise<string> {
    if (!allow) return `The user didn't allow what you asked earlier: ${change}. Don't ask again unless they tell you to.`;
    try {
      const done = await this.send(name, args, true);
      return `The user allowed what you asked earlier, and it's done: ${change}.\n${JSON.stringify(done, null, 2)}`;
    } catch (error) {
      return `The user allowed what you asked earlier, ${change}, but it couldn't be done: ${error instanceof Error ? error.message : String(error)}`;
    }
  }
}
