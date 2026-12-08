import { randomUUID } from "node:crypto";
import { asks } from "./provider.ts";
import { event } from "./wire.ts";

// What OriCode's own tools ask the user before they go on (K-404): the first use of an app on the
// Mac, and a menu tool's change that loosens what guards them. Claude Code fails a tool call after
// ten minutes and the agent learns nothing, and the user is often away longer, so a call waits a
// minute for the answer and then answers that the user was asked. The card stays up after that,
// and after the turn's end; Stop, the thread archived or deleted and the Mac's switch going off
// take it away. An answer that comes once the call has gone on is acted on then, and the thread
// is told with `ask.heard`, which the app sends into its turn or starts one with. Time passing
// allows nothing: only the user's Allow does.

/// How long a call waits for the user's answer. The tests shorten it with ORICODE_ANSWER_WAIT.
const answerWait = Number(process.env.ORICODE_ANSWER_WAIT) || 60_000;

/// One ask on a card in the thread, with a Deny and an Allow of `allowKind`.
export class UserAsk {
  readonly requestId = randomUUID();
  /// The user's answer: true for Allow, false for Deny, undefined when it was taken away.
  readonly answered: Promise<boolean | undefined>;
  /// What the call goes on with: the user's answer, or "late" once the minute is up or the turn
  /// that made the call has ended.
  readonly inTime: Promise<boolean | undefined | "late">;
  private threadId: string;
  private settle!: (allow: boolean | undefined) => void;
  private gone!: () => void;

  /// `late` says what the thread is told of an answer that came after the call went on, once
  /// what it allowed is done.
  constructor(threadId: string, tool: string, input: Record<string, unknown>, allowKind: string, late: (allow: boolean) => string | Promise<string>) {
    this.threadId = threadId;
    this.answered = new Promise((settle) => (this.settle = settle));
    // The one timer, alive while the call waits and called off by the answer.
    const minute = new Promise<"late">((up) => {
      const timer = setTimeout(() => up("late"), answerWait);
      this.gone = () => {
        clearTimeout(timer);
        up("late");
      };
      void this.answered.then(() => clearTimeout(timer));
    });
    this.inTime = Promise.race([this.answered, minute]);
    void this.inTime.then(async (first) => {
      if (first !== "late") return;
      // Nothing waits on the agent's CLI for this answer now, so it may go idle.
      const waiting = asks.get(this.requestId);
      if (waiting) waiting.late = true;
      const allow = await this.answered;
      if (allow !== undefined) event("ask.heard", { threadId, requestId: this.requestId, text: `[OriCode] ${await late(allow)}` });
    });
    asks.set(this.requestId, { threadId, answer: ({ allow }) => this.settle(allow), stop: () => this.settle(undefined) });
    event("ask", {
      threadId,
      requestId: this.requestId,
      kind: "permission",
      tool,
      input,
      choices: [
        { id: "deny", name: "Deny", kind: "reject_once" },
        { id: "allow", name: "Allow", kind: allowKind },
      ],
    });
  }

  /// The turn that made the call has ended without the user's answer: the call went with it, so
  /// the answer is told to the thread when it comes.
  callGone(): void {
    this.gone();
  }

  /// Stop, or the thread or the switch going: the card goes, and nothing is done.
  takeBack(): void {
    if (!asks.delete(this.requestId)) return;
    event("ask.cancelled", { threadId: this.threadId, requestId: this.requestId });
    this.settle(undefined);
  }
}

/// What a call answers once its minute is up, or at once when the same ask is still up.
export function notAnswered(asked: string): Record<string, unknown> {
  return {
    askedTheUser: true,
    answered: false,
    note: `The user was asked ${asked} and hasn't answered yet. Go on with what doesn't need it, and don't ask again: their answer reaches you when it comes, in this turn or in a message that starts one, and an Allow does it then.`,
  };
}
