// Branches as ⌘K works them, on scratch repositories: nothing here touches Claude or a real repo.
import { test, before } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, readFile, realpath, rm, symlink, utimes, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { addWorktree, awayFolder, branch, branches, changedSince, create, friendly, git, notARepository, previous, pull, remote, removeWorktree, switchTo, synced, webURL } from "../git.ts";
import { Thread } from "../thread.ts";
import { top } from "../review.ts";
import { folderCommit, landed, unchanged } from "../merge.ts";

before(() => {
  // The user's own git settings (signing, hooks, a default branch name) stay out of it.
  Object.assign(process.env, {
    GIT_CONFIG_GLOBAL: "/dev/null",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_AUTHOR_NAME: "Test",
    GIT_AUTHOR_EMAIL: "test@example.com",
    GIT_COMMITTER_NAME: "Test",
    GIT_COMMITTER_EMAIL: "test@example.com",
  });
});

async function repo(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), "oricode-git-"));
  await git(dir, ["init", "-q", "-b", "main"]);
  await writeFile(join(dir, "f"), "one\n");
  await git(dir, ["add", "f"]);
  await git(dir, ["commit", "-q", "-m", "one"]);
  return dir;
}

test("create makes the branch and switches to it, and switch goes back", async () => {
  const dir = await repo();
  assert.equal((await create(dir, "try-me")).branch, "try-me");
  assert.equal((await switchTo(dir, "main")).branch, "main");
  const listed = await branches(dir);
  assert.equal(listed.current, "main");
  assert.deepEqual(listed.branches.map((item) => item.name).sort(), ["main", "try-me"]);
});

test("names git wouldn't take are refused in plain words, and so is one that exists", async () => {
  const dir = await repo();
  for (const name of ["bad name", "-foo", "@{-1}", "a..b"]) {
    await assert.rejects(create(dir, name), /isn't a name git takes for a branch/);
  }
  await assert.rejects(create(dir, "main"), /A branch named main already exists/);
});

test("a switch that would overwrite changes says which files, in one line", async () => {
  const dir = await repo();
  await create(dir, "other");
  await writeFile(join(dir, "f"), "two\n");
  await git(dir, ["commit", "-q", "-am", "two"]);
  await switchTo(dir, "main");
  await writeFile(join(dir, "f"), "dirty\n");
  await assert.rejects(switchTo(dir, "other"), (error: Error) => {
    assert.equal(error.message, "Uncommitted changes to f would be overwritten. Commit or stash them first.");
    return true;
  });
});

test("a branch open in another worktree is listed with it, and switching to it says so", async () => {
  const dir = await repo();
  const elsewhere = join(dir, ".worktrees", "t");
  await git(dir, ["worktree", "add", "-q", "-b", "oricode/t", elsewhere]);
  const listed = await branches(dir);
  // git reports the real path, which for the temporary folder starts with /private.
  assert.equal(listed.branches.find((item) => item.name === "oricode/t")?.elsewhere, await realpath(elsewhere));
  assert.equal(listed.branches.find((item) => item.name === "main")?.elsewhere, null);
  await assert.rejects(switchTo(dir, "oricode/t"), /oricode\/t is checked out in another worktree/);
});

test("previous goes back, and says so when there's nothing to go back to", async () => {
  const dir = await repo();
  await assert.rejects(previous(dir), /There's no previous branch here|previous/);
  await create(dir, "next");
  assert.equal((await previous(dir)).branch, "main");
});

test("pull fast-forwards and counts, and a branch without an upstream says so", async () => {
  const origin = await repo();
  const clone = await mkdtemp(join(tmpdir(), "oricode-clone-"));
  await git(clone, ["clone", "-q", origin, "."]);
  await writeFile(join(origin, "f"), "two\n");
  await git(origin, ["commit", "-q", "-am", "two"]);
  assert.equal((await pull(clone)).summary, "Pulled 1 commit.");
  assert.equal((await pull(clone)).summary, "Already up to date.");
  await create(clone, "local");
  await assert.rejects(pull(clone), /no upstream|no tracking/i);
});

test("remote gives the web page for the usual remote spellings", async () => {
  assert.equal(webURL("git@github.com:realmeric/oricode.git"), "https://github.com/realmeric/oricode");
  assert.equal(webURL("ssh://git@github.com/realmeric/oricode"), "https://github.com/realmeric/oricode");
  assert.equal(webURL("https://github.com/realmeric/oricode.git"), "https://github.com/realmeric/oricode");
  assert.equal(webURL("/some/local/path"), null);
  const dir = await repo();
  assert.deepEqual(await remote(dir), { web: null });
  await git(dir, ["remote", "add", "origin", "git@github.com:realmeric/oricode.git"]);
  assert.deepEqual(await remote(dir), { web: "https://github.com/realmeric/oricode" });
});

test("anything else keeps git's first line without its prefix", () => {
  assert.equal(friendly("fatal: something odd\nmore detail"), "something odd");
  assert.equal(friendly("fatal: invalid reference: nope"), "There's no branch called nope.");
});

test("a folder without git is told so in one line, whatever asks", async () => {
  const dir = await mkdtemp(join(tmpdir(), "oricode-plain-"));
  await assert.rejects(branch(dir), { message: notARepository });
  await assert.rejects(branches(dir), { message: notARepository });
  await assert.rejects(addWorktree(dir, "t-1"), { message: notARepository });
  await assert.rejects(top(dir), { message: notARepository });
});

test("a new worktree gets the ignored files .worktreeinclude names, and nothing else git ignores", async () => {
  const dir = await repo();
  await writeFile(join(dir, ".gitignore"), ".env\nsecrets/\nbuild/\n");
  await writeFile(join(dir, ".worktreeinclude"), ".env\nsecrets/\nf\nnotes.txt\n");
  await writeFile(join(dir, ".env"), "KEY=1\n");
  await mkdir(join(dir, "secrets"));
  await writeFile(join(dir, "secrets", "token"), "t\n");
  await mkdir(join(dir, "build"));
  await writeFile(join(dir, "build", "out"), "o\n");
  // Named, but not ignored: it's the checkout's to have or not.
  await writeFile(join(dir, "notes.txt"), "n\n");
  const made = await addWorktree(dir, "inc");
  assert.equal(await readFile(join(made.path, ".env"), "utf8"), "KEY=1\n");
  assert.equal(await readFile(join(made.path, "secrets", "token"), "utf8"), "t\n");
  assert.equal(existsSync(join(made.path, "build")), false);
  assert.equal(existsSync(join(made.path, "notes.txt")), false);
  // A second worktree doesn't pick up the first one's copies.
  const again = await addWorktree(dir, "inc2");
  assert.equal(existsSync(join(again.path, ".worktrees")), false);
});

test("a worktree's branch takes the prefix it's given, and a prefix git wouldn't take is refused before anything is made", async () => {
  const dir = await repo();
  assert.equal((await addWorktree(dir, "a", "meric/")).branch, "meric/a");
  assert.equal((await addWorktree(dir, "b", "")).branch, "b");
  await assert.rejects(addWorktree(dir, "c", "no good/"), /isn't a name git takes for a branch\. Change the prefix in Settings › Source control\./);
  assert.equal(existsSync(join(dir, ".worktrees", "c")), false);
});

test("a worktree is unchanged until a file in it is, from a clean folder or a dirty one", async () => {
  const dir = await repo();
  const clean = await addWorktree(dir, "clean");
  assert.equal(await unchanged(clean.path, clean.branch), true);
  await writeFile(join(clean.path, "new"), "x\n");
  assert.equal(await unchanged(clean.path, clean.branch), false);
  await writeFile(join(dir, "f"), "edited\n");
  const dirty = await addWorktree(dir, "dirty", "oricode/", await folderCommit(dir, dir));
  assert.equal(await unchanged(dirty.path, dirty.branch), true);
  await writeFile(join(dirty.path, "f"), "edited again\n");
  assert.equal(await unchanged(dirty.path, dirty.branch), false);
});

test("a worktree's work has landed once its branch's work is in the folder's HEAD by any git way, and nothing is left uncommitted", async () => {
  /// A thread's worktree with a commit of a new file and one of another, on a folder that has
  /// moved on by a commit of its own. From a dirty folder, the thread commits the folder's edit to
  /// f with its own, or with `own` only its own files, and the folder commits its edit, or with
  /// `kept` keeps it uncommitted.
  async function worked(name: string, from?: "dirty", { own = false, kept = false } = {}) {
    const dir = await repo();
    if (from === "dirty") await writeFile(join(dir, "f"), "edited\n");
    const made = await addWorktree(dir, name, "oricode/", from ? await folderCommit(dir, dir) : undefined);
    await writeFile(join(made.path, name), "work\n");
    await git(made.path, ["add", ...(own ? [name] : ["-A"])]);
    await git(made.path, ["commit", "-q", "-m", "work"]);
    await writeFile(join(made.path, "g"), "more\n");
    await git(made.path, ["add", ...(own ? ["g"] : ["-A"])]);
    await git(made.path, ["commit", "-q", "-m", "more"]);
    if (from === "dirty" && !kept) await git(dir, ["commit", "-q", "-am", "the folder's edit"]);
    await writeFile(join(dir, "h"), "the folder's own\n");
    await git(dir, ["add", "h"]);
    await git(dir, ["commit", "-q", "-m", "own"]);
    return { dir, ...made };
  }
  const waiting = await worked("waiting");
  assert.equal(await landed(waiting.path, waiting.branch, waiting.dir), false);

  const merged = await worked("merged");
  await git(merged.dir, ["merge", "-q", "--no-edit", merged.branch]);
  assert.equal(await landed(merged.path, merged.branch, merged.dir), true);
  // Something left in the worktree since isn't in.
  await writeFile(join(merged.path, "late"), "x\n");
  assert.equal(await landed(merged.path, merged.branch, merged.dir), false);

  const forward = await worked("forward");
  await git(forward.dir, ["reset", "-q", "--hard", "HEAD~1"]);
  await git(forward.dir, ["merge", "-q", "--ff-only", forward.branch]);
  assert.equal(await landed(forward.path, forward.branch, forward.dir), true);

  const picked = await worked("picked");
  await git(picked.dir, ["cherry-pick", `${picked.branch}~1`, picked.branch]);
  assert.equal(await landed(picked.path, picked.branch, picked.dir), true);
  // Half of it picked isn't all of it.
  const half = await worked("half");
  await git(half.dir, ["cherry-pick", `${half.branch}~1`]);
  assert.equal(await landed(half.path, half.branch, half.dir), false);
  // Picked, then the same line changed again on HEAD.
  await git(half.dir, ["cherry-pick", half.branch]);
  await writeFile(join(half.dir, "g"), "changed after\n");
  await git(half.dir, ["commit", "-q", "-am", "after"]);
  assert.equal(await landed(half.path, half.branch, half.dir), true);

  const rebased = await worked("rebased");
  await git(rebased.dir, ["branch", "onto", rebased.branch]);
  await git(rebased.dir, ["rebase", "-q", "main", "onto"]);
  await git(rebased.dir, ["checkout", "-q", "main"]);
  await git(rebased.dir, ["merge", "-q", "--ff-only", "onto"]);
  assert.equal(await landed(rebased.path, rebased.branch, rebased.dir), true);

  const squashed = await worked("squashed");
  await git(squashed.dir, ["merge", "-q", "--squash", squashed.branch]);
  assert.equal(await landed(squashed.path, squashed.branch, squashed.dir), false);
  await git(squashed.dir, ["commit", "-q", "-m", "squashed"]);
  assert.equal(await landed(squashed.path, squashed.branch, squashed.dir), true);

  // Started from a folder with an edit, which came in by the folder's own commit: the thread's
  // two commits picked are all of its work.
  const dirty = await worked("dirty", "dirty");
  await git(dirty.dir, ["cherry-pick", `${dirty.branch}~1`, dirty.branch]);
  assert.equal(await landed(dirty.path, dirty.branch, dirty.dir), true);

  // The thread committed only its own files, so the folder's edit is still uncommitted in its
  // worktree as it started, and in the folder: that isn't the thread's work.
  const kept = await worked("kept", "dirty", { own: true, kept: true });
  await git(kept.dir, ["cherry-pick", `${kept.branch}~1`, kept.branch]);
  assert.equal(await landed(kept.path, kept.branch, kept.dir), true);
  // A file of its own left uncommitted is.
  await writeFile(join(kept.path, "extra"), "x\n");
  assert.equal(await landed(kept.path, kept.branch, kept.dir), false);
  await rm(join(kept.path, "extra"));
  // So is the folder's edit changed further.
  await writeFile(join(kept.path, "f"), "edited further\n");
  assert.equal(await landed(kept.path, kept.branch, kept.dir), false);

  // The same, with the folder's edit committed since and the thread's work squashed onto it.
  const squashedOwn = await worked("squashed-own", "dirty", { own: true });
  await git(squashedOwn.dir, ["merge", "-q", "--squash", squashedOwn.branch]);
  await git(squashedOwn.dir, ["commit", "-q", "-m", "squashed"]);
  assert.equal(await landed(squashedOwn.path, squashedOwn.branch, squashedOwn.dir), true);
});

test("changedSince names what was written from then, from the folder asked about, and nothing older", async () => {
  const dir = await repo();
  await mkdir(join(dir, "sub/deep"), { recursive: true });
  await writeFile(join(dir, "sub/old.txt"), "before\n");
  await utimes(join(dir, "sub/old.txt"), new Date(Date.now() - 60_000), new Date(Date.now() - 60_000));
  const since = Date.now() - 1_000;
  await writeFile(join(dir, "f"), "two\n");
  await writeFile(join(dir, "sub/deep/new.txt"), "new\n");
  assert.deepEqual((await changedSince(join(dir, "sub"), since)).sort(), ["deep/new.txt"]);
  assert.deepEqual((await changedSince(dir, since)).sort(), ["f", "sub/deep/new.txt"]);
});

/// A home as iCloud Drive lays one out: its own folder in ~/Library/Mobile Documents, and with
/// `documents`, Desktop & Documents on, a link there to ~/Documents.
async function icloudHome({ documents = true } = {}): Promise<string> {
  const home = await realpath(await mkdtemp(join(tmpdir(), "oricode-home-")));
  const drive = join(home, "Library", "Mobile Documents", "com~apple~CloudDocs");
  await mkdir(drive, { recursive: true });
  await mkdir(join(home, "Documents"));
  await mkdir(join(home, "Desktop"));
  if (documents) await symlink(join(home, "Documents"), join(drive, "Documents"));
  else await mkdir(join(drive, "Documents"));
  return home;
}

async function repoIn(folder: string): Promise<string> {
  await mkdir(folder, { recursive: true });
  await git(folder, ["init", "-q", "-b", "main"]);
  await writeFile(join(folder, "f"), "one\n");
  await git(folder, ["add", "f"]);
  await git(folder, ["commit", "-q", "-m", "one"]);
  return folder;
}

test("a folder is synced in iCloud Drive's own folder or in Documents while it's linked there, and not through a link kept in one", async () => {
  const home = await icloudHome();
  const drive = join(home, "Library", "Mobile Documents", "com~apple~CloudDocs");
  await mkdir(join(drive, "app"));
  await mkdir(join(home, "Documents", "Projects", "app"), { recursive: true });
  await mkdir(join(home, "Desktop", "app"));
  await mkdir(join(home, "Developer", "app"), { recursive: true });
  await symlink(join(home, "Developer", "app"), join(home, "Documents", "Projects", "linked"));
  assert.equal(await synced(join(drive, "app"), home), true);
  assert.equal(await synced(join(home, "Documents", "Projects", "app"), home), true);
  assert.equal(await synced(join(home, "Documents"), home), true);
  // Desktop isn't linked, so only Documents is on.
  assert.equal(await synced(join(home, "Desktop", "app"), home), false);
  assert.equal(await synced(join(home, "Developer", "app"), home), false);
  assert.equal(await synced(join(home, "Documents", "Projects", "linked"), home), false);
  assert.equal(await synced(join(home, "Documentsx"), home), false);
  // With Desktop & Documents off, iCloud Drive keeps a Documents folder of its own instead.
  const off = await icloudHome({ documents: false });
  await mkdir(join(off, "Documents", "app"));
  assert.equal(await synced(join(off, "Documents", "app"), off), false);
});

test("a synced project's worktree is made in OriCode's own folder, works as one inside the project does, and its folder goes with the last of them", async () => {
  const home = await icloudHome();
  const away = join(home, ".oricode", "OriCode", "worktrees");
  const dir = await repoIn(join(home, "Documents", "My App"));
  await writeFile(join(dir, ".gitignore"), ".env\n");
  await writeFile(join(dir, ".worktreeinclude"), ".env\n");
  await writeFile(join(dir, ".env"), "KEY=1\n");
  await writeFile(join(dir, "f"), "edited\n");
  const made = await addWorktree(dir, "t-one", "oricode/", await folderCommit(dir, dir), away, home);
  const folder = join(away, `My-App-${createHash("sha1").update(dir).digest("hex").slice(0, 6)}`);
  assert.deepEqual(made, { path: join(folder, "t-one"), branch: "oricode/t-one" });
  assert.equal(made.path.includes(" "), false);
  assert.equal(existsSync(join(dir, ".worktrees")), false);
  assert.equal((await readFile(join(dir, ".git", "info", "exclude"), "utf8")).includes("/.worktrees/"), false);
  // Its files are the opener's, its edits uncommitted, and .worktreeinclude's file came along.
  assert.equal(await readFile(join(made.path, "f"), "utf8"), "edited\n");
  assert.equal(await readFile(join(made.path, ".env"), "utf8"), "KEY=1\n");
  assert.equal(await unchanged(made.path, made.branch), true);
  assert.match(await git(dir, ["worktree", "list"]), new RegExp(`${made.path} .*\\[oricode/t-one\\]`));
  const second = await addWorktree(dir, "t-two", "oricode/", undefined, away, home);
  assert.equal(second.path, join(folder, "t-two"));

  await removeWorktree(dir, made.path, made.branch, away);
  assert.equal(existsSync(made.path), false);
  assert.equal(existsSync(folder), true);
  await removeWorktree(dir, second.path, second.branch, away);
  assert.equal(existsSync(folder), false);
  assert.equal(existsSync(away), true);
  assert.equal(await git(dir, ["branch", "--list", "oricode/*"]), "");
  // A folder there that isn't empty, which OriCode didn't fill, stays.
  const third = await addWorktree(dir, "t-three", "oricode/", undefined, away, home);
  await writeFile(join(folder, "mine.txt"), "the user's\n");
  await removeWorktree(dir, third.path, third.branch, away);
  assert.equal(await readFile(join(folder, "mine.txt"), "utf8"), "the user's\n");
});

test("every other project keeps .worktrees, and two synced projects of one name don't share a folder", async () => {
  const home = await icloudHome();
  const away = join(home, ".oricode", "OriCode", "worktrees");
  const here = await repoIn(join(home, "Developer", "app"));
  const made = await addWorktree(here, "t-here", "oricode/", undefined, away, home);
  assert.equal(made.path, join(here, ".worktrees", "t-here"));
  assert.equal(existsSync(away), false);
  await removeWorktree(here, made.path, made.branch, away);
  assert.equal(existsSync(join(here, ".worktrees")), true);
  // With no folder named by the app, a synced project keeps them inside too.
  const synced = await repoIn(join(home, "Documents", "a", "app"));
  assert.equal((await addWorktree(synced, "t-in", "oricode/", undefined, undefined, home)).path, join(synced, ".worktrees", "t-in"));
  const other = await repoIn(join(home, "Documents", "b", "app"));
  const [one, two] = [await addWorktree(synced, "t-1", "oricode/", undefined, away, home), await addWorktree(other, "t-2", "oricode/", undefined, away, home)];
  assert.notEqual(join(one.path, ".."), join(two.path, ".."));
});

test("a Claude thread in a synced project reads and edits the folder its threads' worktrees are in as its own, and one elsewhere gets nothing more", async (t) => {
  const home = await icloudHome();
  const away = join(home, ".oricode", "OriCode", "worktrees");
  const saved = { HOME: process.env.HOME, ORICODE_WORKTREES: process.env.ORICODE_WORKTREES };
  Object.assign(process.env, { HOME: home, ORICODE_WORKTREES: away });
  t.after(() => {
    for (const [key, value] of Object.entries(saved)) value === undefined ? delete process.env[key] : (process.env[key] = value);
  });
  const launched: any[] = [];
  const launch = ((args: { options: any }) => {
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
  const syncedProject = await repoIn(join(home, "Documents", "app"));
  const elsewhere = await repoIn(join(home, "Developer", "app"));
  for (const cwd of [syncedProject, elsewhere]) {
    const thread = new Thread("k412", "claude", launch);
    await thread.send({ threadId: "k412", cwd, text: "Go", permissionMode: "default" });
    thread.close();
  }
  assert.deepEqual(launched.map((options) => options.additionalDirectories), [[await awayFolder(syncedProject)], undefined]);
  assert.equal((await addWorktree(syncedProject, "t-1")).path, join((await awayFolder(syncedProject))!, "t-1"));
});

test("a folder below a synced repository's top, or one of its worktrees, names the folder its worktrees are made in", async () => {
  const home = await icloudHome();
  const away = join(home, ".oricode", "OriCode", "worktrees");
  const dir = await repoIn(join(home, "Documents", "app"));
  await mkdir(join(dir, "web", "src"), { recursive: true });
  await writeFile(join(dir, "web", "src", "x"), "x\n");
  await git(dir, ["add", "-A"]);
  await git(dir, ["commit", "-q", "-m", "web"]);
  const folder = await awayFolder(dir, away, home);
  // A project that is a subfolder of its repository makes its worktrees there, and a thread
  // working further down is given the same folder.
  const made = await addWorktree(join(dir, "web"), "t-web", "oricode/", undefined, away, home);
  assert.equal(join(made.path, ".."), folder);
  assert.equal(await awayFolder(join(dir, "web", "src"), away, home), folder);
  const inside = await addWorktree(dir, "t-in", "oricode/", undefined, undefined, home);
  assert.equal(await awayFolder(join(inside.path, "web"), away, home), folder);
  assert.equal(await awayFolder(join(home, "Documents"), away, home), undefined);
});
