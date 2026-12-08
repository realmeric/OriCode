import { notAnswered, UserAsk } from "./asking.ts";
import { askApp, Unanswered } from "./threads.ts";

// Seeing and using the Mac (K-290): a picture of an app's window, and clicks, keys and scrolls in
// it, served beside the thread tools while Settings › Agents has it on, and not listed at all while
// it's off. The app does the work, since it's the one macOS gave Screen Recording and
// Accessibility to: each call goes to it as an event and waits for its `app.reply`. The first call
// on an app in a thread asks the user in that thread, and an app allowed stays allowed for the
// thread until the engine ends or the switch goes off; nothing protected is read before that
// answer. The app never lets an agent see or use OriCode's own windows, where a click could answer
// the agent's own ask.

const app = { type: "string", description: "The app, by the name list_apps gives, such as Safari or OriCode Molten, or its bundle id." };

export const listApps = {
  name: "list_apps",
  description:
    "List the apps running on the user's Mac that have windows: each one's name, bundle id, whether it's in front, and whether this thread may see and use it yet. " +
    "It reads nothing from inside them. OriCode itself is never listed: you can't see or use its windows.",
  inputSchema: { type: "object", properties: {} },
};

export const screenshot = {
  name: "screenshot",
  description:
    "Take a picture of one of an app's windows, the frontmost unless `window` names another, and get it back as an image with the window's title and its other windows' titles. " +
    "The first call on an app in this thread asks the user to let you see and use it, and waits up to a minute for their answer. With none by then it says so and you go on with what doesn't need the app: the answer reaches you when it comes. " +
    "The picture is in points, at most 1568 pixels on its longer side, and its pixels are what click and scroll take: take one before you click, and another after to see what happened.",
  inputSchema: {
    type: "object",
    properties: {
      app,
      window: { type: "string", description: "Part of a window's title, for a window other than the frontmost." },
    },
    required: ["app"],
  },
};

const point = {
  x: { type: "number", description: "Pixels from the left of the app's latest screenshot." },
  y: { type: "number", description: "Pixels from the top of the app's latest screenshot." },
};

export const click = {
  name: "click",
  description:
    "Click in the window of the app's latest screenshot, at a point in that picture's pixels. The app comes to the front first, and the pointer moves there. " +
    "Take a screenshot of the app first; take another after to see what the click did.",
  inputSchema: {
    type: "object",
    properties: {
      app,
      ...point,
      button: { type: "string", enum: ["left", "right"], description: "Left when left out." },
      clicks: { type: "number", description: "2 for a double click. 1 when left out." },
    },
    required: ["app", "x", "y"],
  },
};

export const typeText = {
  name: "type_text",
  description: "Type text into the app, wherever its keyboard focus is: click the field first. The app comes to the front first.",
  inputSchema: {
    type: "object",
    properties: { app, text: { type: "string", description: "What to type." } },
    required: ["app", "text"],
  },
};

export const pressKey = {
  name: "press_key",
  description:
    "Press a key or a combination in the app, as `cmd+,`, `cmd+shift+k`, `return`, `escape`, `tab`, `space`, `delete`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown` or `f1` to `f12`, letters and digits as themselves. " +
    "Modifiers are cmd, shift, option and ctrl. The app comes to the front first.",
  inputSchema: {
    type: "object",
    properties: { app, keys: { type: "string", description: "The key, with its modifiers joined by +." } },
    required: ["app", "keys"],
  },
};

export const scroll = {
  name: "scroll",
  description: "Scroll at a point in the window of the app's latest screenshot, by lines: positive `down` scrolls down, negative up, and `right` the same across.",
  inputSchema: {
    type: "object",
    properties: {
      app,
      ...point,
      down: { type: "number", description: "Lines to scroll down, negative for up." },
      right: { type: "number", description: "Lines to scroll right, negative for left." },
    },
    required: ["app", "x", "y"],
  },
};

export const macTools = [listApps, screenshot, click, typeText, pressKey, scroll];

const names = new Set(macTools.map((tool) => tool.name));

export function isMacTool(name: string): boolean {
  return names.has(name);
}

/// What a session with the tools is told of them, where its agent has somewhere to hear it.
export const seeing =
  "With the oricode MCP server's list_apps, screenshot, click, type_text, press_key and scroll, which your tool search finds where they aren't among your tools yet, you can see and use the apps on the user's Mac: a picture of an app's window, and clicks, keys and scrolls in it. " +
  "Use them to check what you built in the running app, an interface change say, or when the user asks you to. The user lets you use each app once in this thread, and your first call on one asks them. " +
  "A click lands at a point in the app's latest screenshot, so take one before you click and another after. You can't see or use OriCode's own windows.";

/// A tool's answer that carries a picture, which the MCP server sends as an image beside the text.
export class Pictured {
  readonly data: string;
  readonly mimeType: string;
  readonly rest: Record<string, unknown>;

  constructor(data: string, mimeType: string, rest: Record<string, unknown>) {
    this.data = data;
    this.mimeType = mimeType;
    this.rest = rest;
  }
}

/// An app as the app finds it, which is what the user allows.
type Found = { name: string; bundleId: string };

/// A thread's calls on the Mac, with the apps the user has let it see and use.
export class Hands {
  private allowed = new Set<string>();
  /// The question out on each app, by bundle id, while its card is up: a second call on it waits
  /// on the same answer, or gets the same "asked" once the first call has gone on.
  private asking = new Map<string, UserAsk>();
  private threadId: string;

  constructor(threadId: string) {
    this.threadId = threadId;
  }

  async call(name: string, args: Record<string, any>): Promise<unknown> {
    if (name === "list_apps") {
      const listed = (await this.ask("mac.apps", {})) as { apps?: { bundleId: string }[] };
      return { apps: (listed.apps ?? []).map((one) => ({ ...one, allowed: this.allowed.has(one.bundleId) })) };
    }
    const [asked, fields] = request(name, args);
    const found = await this.find(args.app);
    if (!this.allowed.has(found.bundleId)) {
      const answer = await this.question(found);
      if (answer === "late") return notAnswered(`to let this thread see and use ${found.name}`);
      if (!answer) throw new Error(`The user didn't let this thread see and use ${found.name}. Don't try it again in this turn unless they ask you to.`);
    }
    const answer = (await this.ask(asked, { bundleId: found.bundleId, ...fields })) as Record<string, unknown>;
    if (asked !== "mac.screenshot") return answer;
    const { image, mimeType, ...rest } = answer;
    if (typeof image !== "string") throw new Error("OriCode took no picture of that window.");
    return new Pictured(image, typeof mimeType === "string" ? mimeType : "image/jpeg", rest);
  }

  /// The app the call names, as the app finds it.
  private async find(named: unknown): Promise<Found> {
    const wanted = String(named ?? "").trim();
    if (!wanted) throw new Error("Name the app in `app`, as list_apps gives it.");
    return (await this.ask("mac.find", { app: wanted })) as Found;
  }

  /// One ask in the thread, answered from its card like any permission: Allow or Deny. An Allow
  /// that comes after the call went on lets the thread use the app from then.
  private question(found: Found): Promise<boolean | undefined | "late"> {
    const up = this.asking.get(found.bundleId);
    if (up) return up.inTime;
    const ask = new UserAsk(this.threadId, "Mac", { app: found.name, bundleId: found.bundleId }, "allow_always", (allow) =>
      allow ? `The user let you see and use ${found.name} now, which you asked earlier.` : `The user didn't let you see and use ${found.name}, which you asked earlier. Don't ask again unless they tell you to.`,
    );
    this.asking.set(found.bundleId, ask);
    void ask.answered.then((allow) => {
      if (this.asking.get(found.bundleId) === ask) this.asking.delete(found.bundleId);
      if (allow) this.allowed.add(found.bundleId);
    });
    return ask.inTime;
  }

  /// The user allowed the app on an ask a quit cut off, which comes back with the send that
  /// carries the answer.
  grant(bundleId: string): void {
    this.allowed.add(bundleId);
  }

  /// The turn ended: a call still waiting went with it, and its answer is told to the thread.
  turnEnded(): void {
    for (const ask of this.asking.values()) ask.callGone();
  }

  /// Stop, or the thread closing: the cards go, and no app is let in by them.
  takeBack(): void {
    for (const ask of this.asking.values()) ask.takeBack();
  }

  /// The switch went off: every app is asked about again once it's back on.
  forget(): void {
    this.allowed.clear();
    this.takeBack();
  }

  private async ask(name: string, fields: Record<string, unknown>): Promise<unknown> {
    try {
      return await askApp(name, { threadId: this.threadId, ...fields });
    } catch (error) {
      if (error instanceof Unanswered) throw new Error("OriCode took too long to do that on the Mac. Take a screenshot to see whether it happened.");
      throw error;
    }
  }
}

/// The event a call on an app becomes and what goes with it, checked before anyone is asked.
function request(name: string, args: Record<string, any>): [string, Record<string, unknown>] {
  switch (name) {
    case "screenshot":
      return ["mac.screenshot", typeof args.window === "string" && args.window.trim() ? { window: args.window.trim() } : {}];
    case "click":
      return ["mac.click", { ...at(args), button: args.button === "right" ? "right" : "left", clicks: args.clicks === 2 ? 2 : 1 }];
    case "type_text": {
      const text = String(args.text ?? "");
      if (!text) throw new Error("Say what to type in `text`.");
      return ["mac.type", { text }];
    }
    case "press_key": {
      const keys = String(args.keys ?? "").trim();
      if (!keys) throw new Error("Name the key in `keys`, such as cmd+, or return.");
      return ["mac.key", { keys }];
    }
    case "scroll": {
      const down = Number(args.down ?? 0);
      const right = Number(args.right ?? 0);
      if (!Number.isFinite(down) || !Number.isFinite(right) || (down === 0 && right === 0)) throw new Error("Say how far to scroll in `down` or `right`, in lines.");
      return ["mac.scroll", { ...at(args), down: Math.round(down), right: Math.round(right) }];
    }
    default:
      throw new Error(`OriCode has no tool called ${name}.`);
  }
}

function at(args: Record<string, any>): { x: number; y: number } {
  const x = Number(args.x);
  const y = Number(args.y);
  if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0) throw new Error("Give `x` and `y` in the pixels of the app's latest screenshot.");
  return { x, y };
}
