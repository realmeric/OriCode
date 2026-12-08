import Foundation
import SwiftData

/// A plan that runs itself (K-297): the tasks a thread added with add_tasks' `run` start as
/// threads under it, its owner, each once every task it waits on is done, its thread's turn over
/// and its worktree's work merged into the owner's folder. A task's thread is opened as
/// open_thread opens one, under the same ceiling and mode, so it is a full thread the user can
/// write into and stop. Its turn ending by itself makes the task done, its last reply the result;
/// stopped or failed, the task is stuck, and what waits on it doesn't start. The owner hears each
/// end in wait_plan, or in a message when it isn't working. Nothing polls: the plan moves when a
/// turn ends, a task changes, a merge comes in, a turn starts, a thread is deleted or the engine
/// is ready again; while it's gone, nothing starts and nobody is told. Work its owner brings in
/// with git counts as merged, looked for at its plan calls and the end of its turns (landWork).
extension AppModel {
    /// The tasks a thread runs, in every project.
    func runTasks(of owner: UUID) -> [PlanTask] {
        projects.flatMap(\.tasks).filter { $0.owner == owner }
    }

    /// A thread a limit stopped has gone on at the reset: a run task it works no longer waits, and
    /// the thread that opened it, its owner for a task, hears that it went on, unless `telling` is
    /// false for a wait it was never told of.
    func wentOn(_ chat: Chat, telling: Bool = true) {
        for task in projects.flatMap(\.tasks) where task.thread == chat.id && task.owner != nil && task.state == "working" {
            task.note = ""
            task.updatedAt = .now
        }
        guard telling, let opener = chat.openedBy.flatMap(self.chat(withID:)) else { return }
        conversation(for: opener).threadAct(ThreadAct(act: .wentOn, by: false, thread: chat.id, title: chat.title, reason: ""))
    }

    /// Whether a task its plan runs can start now, by what it waits on: each done and its work,
    /// from a worktree, merged. One done by hand counts at once, its thread at work or not. A task
    /// that goes back to its thread waits for that thread's turn to end.
    func startable(_ task: PlanTask) -> Bool {
        guard let project = task.project, task.owner != nil, task.state == "open", !startingTasks.contains(task.id),
              task.thread.map({ conversations[$0]?.running != true }) ?? true
        else { return false }
        let plan = ProjectPlan(project)
        guard plan.state(of: task) == .ready else { return false }
        return task.waitsOn.compactMap { number in plan.tasks.first { $0.number == number } }.allSatisfy { !$0.unmerged }
    }

    /// Starts what waits for a place, oldest first, as long as the ceiling leaves room past the
    /// leads owed a wake: every task that can start, from when it could, and every thread queued at
    /// the ceiling, from when it was (Queued.swift).
    func runPlans() {
        // Nothing starts while the offer to continue what a death cut off waits on the user.
        guard engineState == .ready, cutOff.isEmpty else { return }
        let ready = projects.flatMap(\.tasks).filter { task in
            guard let owner = task.owner.flatMap(chat(withID:)), !owner.archived, !owner.planHeld else { return false }
            return startable(task)
        }
        let threads = queuedThreads().filter { !$0.archived && conversations[$0.id]?.running != true }
        let waiting = (ready.map { (since: readySince($0), number: $0.number, task: $0 as PlanTask?, thread: nil as Chat?) }
            + threads.map { (since: $0.queuedAt ?? .now, number: 0, task: nil, thread: $0) })
            .sorted { ($0.since, $0.number) < ($1.since, $1.number) }
        guard !waiting.isEmpty else { return }
        let wakes = leadsToWake().count
        for next in waiting {
            guard hasPlace(wakes: wakes) else { return }
            if let task = next.task { start(task) } else if let thread = next.thread { startQueued(thread) }
        }
    }

    /// Since when a task could start: when it was added, or the last of what it waits on changed.
    private func readySince(_ task: PlanTask) -> Date {
        let plan = task.project?.tasks ?? []
        return task.waitsOn.compactMap { number in plan.first { $0.number == number }?.updatedAt }.reduce(task.createdAt, max)
    }

    /// The task's thread, opened under its owner with what the owner asked for it, or the thread
    /// that worked it before, while it's there.
    private func start(_ task: PlanTask) {
        guard let owner = task.owner, let project = task.project else { return }
        if let thread = task.thread.flatMap(chat(withID:)), !thread.archived { return resume(task, in: thread) }
        startingTasks.insert(task.id)
        let plan = ProjectPlan(project)
        let after = task.waitsOn.compactMap { number in plan.tasks.first { $0.number == number }?.name }
        var request = ThreadRequest(parent: owner, text: task.brief)
        request.title = task.title
        request.reason = after.isEmpty ? task.name : "\(task.name), after \(after.joined(separator: " and "))"
        request.agent = task.agent
        request.model = task.model
        request.effort = task.effort
        request.worktree = task.worktree
        request.task = task.name
        Task {
            defer { startingTasks.remove(task.id) }
            do {
                let (chat, _) = try await openThread(request)
                if chat.worktreeBranch != nil { task.unmerged = true }
                save()
            } catch {
                startingTasks.remove(task.id)
                // Full just now: it starts once a thread ends.
                guard (error as? Refused)?.full != true, task.state == "open" else { return }
                task.state = "stuck"
                task.note = error.localizedDescription
                task.updatedAt = .now
                task.heard = false
                save()
                planChanged(task)
            }
        }
    }

    /// A task set back to ready goes back to the thread that worked it, which takes it up again
    /// from where it left off.
    private func resume(_ task: PlanTask, in thread: Chat) {
        task.state = "working"
        task.updatedAt = .now
        if thread.worktreeBranch != nil { task.unmerged = true }
        let owner = task.owner.flatMap(chat(withID:))
        if let owner { conversation(for: thread).threadAct(ThreadAct(act: .messaged, by: false, thread: owner.id, title: owner.title, reason: "\(task.name) is ready again")) }
        let text = "[OriCode] \(task.name) · \(task.title) is ready again, and comes back to this thread. Take it up from where you left off." + (task.note.isEmpty ? "" : " Its note: \(task.note)")
        if send(text, images: [], in: thread, from: owner) {
            save()
            return
        }
        task.state = "stuck"
        task.note = "Its thread couldn't take it up again."
        task.heard = false
        save()
        // After the start that called this, which goes on with what it had found startable.
        Task { planChanged(task) }
    }

    /// A thread's turn ended: the run task it works is stuck when the turn was stopped or failed,
    /// and one that ended by itself is done once the thread no longer works (planWorkEnded); the
    /// owners hear what ended, and whatever can start now starts. A task its owner works itself is
    /// left to it. `stopped` is a turn the engine took with it, which no turn.done ended.
    func planTurnEnded(_ id: UUID, stopped: Bool = false) {
        let byUser = conversations[id]?.running != true && stoppedByUser.remove(id) != nil
        var worktrees: [PlanTask] = []
        if let conversation = conversations[id] {
            for task in projects.flatMap(\.tasks) where task.thread == id && task.owner != nil && task.owner != id && task.state == "working" {
                if conversation.endedByItself, !stopped {
                    continue
                } else if !stopped, !byUser, let resumeAt = conversation.chat.resumeAt {
                    // A limit stopped it and it goes on by itself at the reset, or the network did
                    // and it tries again, so it still works, and its owner hears once it has gone
                    // on (resumeDue).
                    task.note = "\(conversation.chat.retries == nil ? "Limit" : "Trying again") · \(Limit.time(resumeAt))"
                    task.updatedAt = .now
                    save()
                    continue
                } else {
                    task.state = "stuck"
                    task.note = byUser && !stopped ? Self.stoppedByYou
                        : conversation.turnLimit.map { _ in "Limit" } ?? Self.whyStopped(conversation)
                }
                task.updatedAt = .now
                task.heard = false
                save()
                stuckLine(task)
            }
        }
        settle(worktrees, after: id)
    }

    /// A thread no longer works: a run task whose turn ended by itself there is done, its last
    /// reply the result. Heard at workEnded, so not before what the turn left running has ended
    /// and the threads it set going have been heard, and at launch, for work a quit ended.
    func planWorkEnded(_ id: UUID) {
        let tasks = projects.flatMap(\.tasks).filter { $0.thread == id && $0.owner != nil && $0.owner != id && $0.state == "working" }
        guard !tasks.isEmpty, let chat = chat(withID: id), !works(chat), !chat.quitMidTurn, !cutOff.contains(id),
              conversations[id]?.endedByItself != false
        else { return }
        var worktrees: [PlanTask] = []
        for task in tasks {
            task.state = "done"
            if task.note.isEmpty { task.note = lastReply(of: chat).map(Self.firstLine(of:)) ?? "" }
            task.updatedAt = .now
            // Its owner hears of it once its worktree is known to hold work or is gone. What
            // came in from it before this turn isn't all of its work.
            if chat.worktreeBranch != nil {
                task.unmerged = true
                task.heard = true
                worktrees.append(task)
            } else {
                task.heard = false
            }
        }
        save()
        settle(worktrees, after: id)
    }

    /// Stop on a thread whose turn is over, the user's or stop_thread's, ends the run task it
    /// works as a Stop in its turn would: stuck, with what waits on it held.
    func planStoppedAfterTurn(_ chat: Chat, byUser: Bool) {
        let tasks = projects.flatMap(\.tasks).filter { $0.thread == chat.id && $0.owner != nil && $0.owner != chat.id && $0.state == "working" }
        guard !tasks.isEmpty else { return }
        for task in tasks {
            task.state = "stuck"
            task.note = byUser ? Self.stoppedByYou : "Stopped"
            task.updatedAt = .now
            task.heard = false
            stuckLine(task)
        }
        save()
        settle([], after: chat.id)
    }

    /// The owners hear what ended and what can start starts, once the done tasks' worktrees are
    /// known to hold work.
    private func settle(_ worktrees: [PlanTask], after id: UUID) {
        guard !worktrees.isEmpty || !landing(of: id).isEmpty else {
            tellOwners()
            runPlans()
            return
        }
        Task {
            await dropUnchanged(worktrees)
            // Its owner may have its work already, from a turn before this one.
            for owner in Set(worktrees.compactMap(\.owner) + [id]) { await landWork(of: owner) }
            tellOwners()
            runPlans()
        }
    }

    /// The owner's tasks whose work may have come into its folder by git: each waits to be merged,
    /// from a worktree whose thread isn't at work.
    private func landing(of owner: UUID) -> [(task: PlanTask, thread: Chat, branch: String)] {
        runTasks(of: owner).compactMap { task in
            guard task.unmerged, let thread = task.thread.flatMap(chat(withID:)), let branch = thread.worktreeBranch,
                  conversations[thread.id]?.running != true else { return nil }
            return (task, thread, branch)
        }
    }

    /// A task's work its owner brought in with git, by merging, fast-forwarding, cherry-picking or
    /// rebasing its branch, counts as merged once all of it is in the owner's folder's HEAD and
    /// nothing of its thread's own is left uncommitted in its worktree, and what waits on it
    /// starts. Its owner still hears how it ended. Looked for when the owner calls a plan tool and
    /// when its turn or a task's thread's ends, and git is asked only of the tasks that wait to be
    /// merged.
    func landWork(of owner: UUID) async {
        guard let folder = chat(withID: owner)?.cwd else { return }
        var landed = false
        for (task, thread, branch) in landing(of: owner) {
            let params: JSON = ["path": .string(thread.cwd), "branch": .string(branch), "folder": .string(folder)]
            guard (try? await engine.request("worktree.landed", params))?["landed"]?.bool == true,
                  task.unmerged, thread.worktreeBranch == branch, conversations[thread.id]?.running != true
            else { continue }
            task.unmerged = false
            landed = true
        }
        guard landed else { return }
        save()
        runPlans()
    }

    /// A done task's thread that changed nothing in its worktree has nothing to merge: the
    /// worktree and its branch go, the thread works in its owner's folder from then on, and the
    /// owner isn't asked to merge it, which it may well not do, leaving both behind.
    private func dropUnchanged(_ tasks: [PlanTask]) async {
        for task in tasks {
            defer { task.heard = false }
            guard let thread = task.thread.flatMap(chat(withID:)), let branch = thread.worktreeBranch,
                  let owner = task.owner.flatMap(chat(withID:)), let root = thread.project?.path, let followers = followers(of: thread),
                  (try? await engine.request("worktree.unchanged", ["path": .string(thread.cwd), "branch": .string(branch)]))?["unchanged"]?.bool == true
            else { continue }
            endShells(of: thread)
            guard (try? await engine.request("worktree.remove", ["cwd": .string(root), "path": .string(thread.cwd), "branch": .string(branch)])) != nil else { continue }
            thread.worktreeBranch = nil
            for follower in followers { follower.cwd = owner.cwd }
            thread.cwd = owner.cwd
            task.unmerged = false
            refreshBranch(for: thread)
        }
        save()
    }

    /// What ended unheard is told and what can start starts: once the engine is ready, at launch
    /// or back after it stopped, and once a task is deleted. A task whose thread's turn had ended
    /// with something left running, which the quit or the engine took with it, is done.
    func movePlans() {
        for id in Set(projects.flatMap(\.tasks).filter { $0.owner != nil && $0.state == "working" }.compactMap(\.thread)) { planWorkEnded(id) }
        tellOwners()
        runPlans()
    }

    /// A thread is deleted: a task it worked can't end there, so it's stuck, as is one done whose
    /// work in its worktree nobody can merge any more.
    func planThreadDeleted(_ id: UUID) {
        let held = projects.flatMap(\.tasks).filter { $0.thread == id && $0.owner != nil && ($0.state == "working" || $0.unmerged) }
        guard !held.isEmpty else { return }
        for task in held {
            task.note = task.state == "working" ? "Its thread was deleted before it finished." : "Its thread was deleted before its work was merged."
            task.state = "stuck"
            task.unmerged = false
            task.heard = false
            task.updatedAt = .now
            stuckLine(task)
        }
        save()
        movePlans()
    }

    /// A run task changed outside its thread's turn ending: by update_task, Stop on ⌘⇧I or a
    /// thread that couldn't open.
    func planChanged(_ task: PlanTask) {
        if task.state == "stuck", !task.heard { stuckLine(task) }
        tellOwners()
        runPlans()
    }

    /// A thread starts a turn: a run task it was stuck on is taken up again, so the user writing
    /// into a stopped task's thread finishes it, and a stopped owner's plan goes on. Called as a
    /// send starts one and as any turn is heard to start, a message it took up after its turn, a
    /// new session or a quit's pickup, which no send started.
    func planTurnStarts(in chat: Chat) {
        stoppedByUser.remove(chat.id)
        for task in projects.flatMap(\.tasks) where task.thread == chat.id && task.owner != nil && task.owner != chat.id && task.state == "stuck" {
            task.state = "working"
            task.note = ""
            task.updatedAt = .now
        }
        if chat.planHeld {
            chat.planHeld = false
            runPlans()
        }
    }

    /// A task stuck stops what waits on it: its owner's transcript says so, with why.
    private func stuckLine(_ task: PlanTask) {
        guard task.state == "stuck", let owner = task.owner.flatMap(chat(withID:)) else { return }
        let waiting = dependents(of: task).map(\.name)
        let thread = task.thread.flatMap(chat(withID:))
        let waits = waiting.isEmpty ? nil : "\(waiting.joined(separator: " and ")) \(waiting.count == 1 ? "waits" : "wait") on it"
        let act = ThreadAct(act: .stuck, by: false, thread: thread?.id ?? owner.id, title: thread?.title ?? task.title,
                            reason: [task.note.nonEmpty, waits].compactMap(\.self).joined(separator: " · "), what: task.name)
        line("thread.act", act.json, in: owner) { $0.threadAct(act) }
    }

    /// The tasks that wait on it, at any depth, not done.
    func dependents(of task: PlanTask) -> [PlanTask] {
        guard let project = task.project else { return [] }
        var found: [PlanTask] = []
        var next = [task.number]
        while let number = next.popLast() {
            for other in project.tasks where other.waitsOn.contains(number) && other.state != "done" && !found.contains(where: { $0.id == other.id }) {
                found.append(other)
                next.append(other.number)
            }
        }
        return found.sorted { $0.number < $1.number }
    }

    /// The ends an owner hasn't heard, of tasks whose thread's turn is over.
    func unheard(of owner: UUID) -> [PlanTask] {
        runTasks(of: owner).filter { task in
            !task.heard && (task.state == "done" || task.state == "stuck") && task.thread.map { conversations[$0]?.running != true } ?? true
        }.sorted { $0.number < $1.number }
    }

    /// Each owner with ends unheard hears them: in its wait_plan while it works, or else in a
    /// turn OriCode starts with them, when its last turn wasn't stopped.
    private func tellOwners() {
        guard engineState == .ready, cutOff.isEmpty else { return }
        for owner in Set(projects.flatMap(\.tasks).compactMap(\.owner)) {
            let ended = unheard(of: owner)
            guard !ended.isEmpty else { continue }
            if conversations[owner]?.running == true {
                wakePlanWaits(of: owner)
                continue
            }
            guard let chat = chat(withID: owner), !chat.archived, !chat.planHeld,
                  conversations.values.count(where: \.running) + startingTasks.count < threadsAtOnce
            else { continue }
            let text = report(ended, to: owner)
            guard whyTooLong(text, for: chat) == nil, !heldInBlock(chat), conversation(for: chat).waitingAfterQuit == false else { continue }
            guard send(text, images: [], in: chat, internal: true) else { continue }
            for task in ended { task.heard = true }
            save()
        }
    }

    /// wait_plan's calls the owner has running answer now.
    private func wakePlanWaits(of owner: UUID) {
        guard let waits = turnWaits[owner] else { return }
        for (key, wait) in waits where wait.plan {
            wait.timer.cancel()
            wait.done.resume()
            turnWaits[owner]?[key] = nil
        }
        if turnWaits[owner]?.isEmpty == true { turnWaits[owner] = nil }
    }

    /// What an owner that isn't working is sent when tasks it runs have ended.
    private func report(_ ended: [PlanTask], to owner: UUID) -> String {
        var parts = ended.map { task in
            let thread = task.thread.flatMap(chat(withID:))
            let named = "\(task.name) · \(task.title)"
            guard task.state == "done" else {
                let waiting = dependents(of: task).map(\.name)
                return "\(named) is stuck: \(task.note)" + (waiting.isEmpty ? "" : " \(waiting.joined(separator: " and ")) \(waiting.count == 1 ? "waits" : "wait") on it and won't start until it's done.") + (task.note == Self.stoppedByYou ? " The user stopped it, so leave it to them." : "")
            }
            let reply = thread.flatMap { lastReply(of: $0) } ?? "It gave no reply."
            let merge = task.unmerged ? "\n\nIts work is in its worktree, on \(thread?.worktreeBranch ?? "its branch"): bring it in with merge_thread, thread \(thread?.id.uuidString ?? ""), or with git and a commit." : ""
            return "\(named) is done. Its last reply:\n\n\(reply)\(merge)"
        }
        parts.append(runTasks(of: owner).allSatisfy { $0.state == "done" } ? "Every task of the plan you run is done." : "Call wait_plan for the rest of the plan.")
        return "[OriCode] Tasks of the plan you run have ended.\n\n" + parts.joined(separator: "\n\n")
    }

    /// wait_plan: answered at once with what ended unheard, an ask, or a plan with nothing left to
    /// happen without the owner; else when a task it runs ends, an ask comes, or five minutes pass.
    /// It gives what ended and what that holds up, never the whole plan, which read_plan reads.
    func waitPlan(from asking: UUID, within limit: Duration = .seconds(300)) async throws -> JSON {
        guard let owner = chat(withID: asking) else { throw Refused(why: "The thread that asked is gone.") }
        guard !runTasks(of: asking).isEmpty else { throw Refused(why: "This thread runs no task of the plan. add_tasks with `run` starts some.") }
        await landWork(of: asking)
        if unheard(of: asking).isEmpty, asksHeld(by: asking).isEmpty, !settled(asking) {
            let key = UUID()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let timer = Task {
                    guard (try? await Task.sleep(for: limit)) != nil else { return }
                    self.turnWaits[asking]?.removeValue(forKey: key)?.done.resume()
                }
                turnWaits[asking, default: [:]][key] = TurnWait(done: done, timer: timer, waiter: asking, plan: true)
            }
        }
        var answer: [String: JSON] = [:]
        let held = asksHeld(by: asking)
        if !held.isEmpty {
            answer["asks"] = .array(held.map { told($0, to: owner) })
            for waiting in held { heldAskRead(waiting.id) }
            answer["note"] = .string("A thread you set going asks you something. Answer each ask with answer_ask, then call wait_plan again.")
            return .object(answer)
        }
        let ended = unheard(of: asking)
        answer["ended"] = .array(ended.map { task in
            let thread = task.thread.flatMap(chat(withID:))
            var json: [String: JSON] = ["id": .string(task.name), "title": .string(task.title), "state": .string(task.state)]
            if let thread { json["thread"] = ["id": .string(thread.id.uuidString), "title": .string(thread.title)] }
            if task.state == "done" {
                json["reply"] = thread.flatMap { lastReply(of: $0) }.map(JSON.string) ?? .null
                if task.unmerged {
                    json["merge"] = true
                    if let branch = thread?.worktreeBranch { json["branch"] = .string(branch) }
                }
            } else {
                json["note"] = .string(task.note)
                let waiting = dependents(of: task).map(\.name)
                if !waiting.isEmpty { json["wontStart"] = .array(waiting.map(JSON.string)) }
                // Taking it up again would undo the user's Stop.
                if task.note == Self.stoppedByYou { json["stoppedByUser"] = .string("The user stopped its thread. Don't message it or reopen the task yourself: tell the user what waits on it, and they'll write into its thread when they want it to go on.") }
            }
            return .object(json)
        })
        // An answer the engine took with it reached nobody, so its ends are told once it's back.
        if engineState == .ready {
            for task in ended { task.heard = true }
            save()
        }
        let tasks = runTasks(of: asking)
        let done = tasks.allSatisfy { $0.state == "done" }
        answer["planDone"] = .bool(done)
        if done {
            answer["note"] = .string("Every task you run is done." + (tasks.contains(where: \.unmerged) ? " Merge the ones that say merge before you bring their results together." : " Bring their results together."))
        } else if ended.isEmpty {
            answer["note"] = .string(settled(asking) ? whyStill(asking) : stillGoing(tasks))
        } else if tasks.contains(where: \.unmerged) {
            answer["note"] = .string("Bring each done task that says merge into your folder, with merge_thread or with git and a commit, since what waits on it starts once it's in; then call wait_plan again.")
        }
        return .object(answer)
    }

    /// Nothing more happens in the plan without its owner: no task working or starting, and none
    /// that could start but for the ceiling.
    private func settled(_ owner: UUID) -> Bool {
        let tasks = runTasks(of: owner)
        return !tasks.contains { $0.state == "working" || startingTasks.contains($0.id) || startable($0) }
    }

    /// What a plan that isn't settled is doing, when five minutes brought no end.
    private func stillGoing(_ tasks: [PlanTask]) -> String {
        func names(_ some: [PlanTask]) -> String { some.map(\.name).joined(separator: " and ") }
        let working = tasks.filter { $0.state == "working" }
        let starting = tasks.filter { startingTasks.contains($0.id) }
        let room = tasks.filter(startable)
        var still: [String] = []
        if !working.isEmpty { still.append("Still working: \(working.map(\.name).joined(separator: ", ")).") }
        if !starting.isEmpty { still.append("\(names(starting)) \(starting.count == 1 ? "is" : "are") starting.") }
        if !room.isEmpty { still.append("\(names(room)) \(room.count == 1 ? "starts" : "start") once fewer threads are working than the user allows at once.") }
        return (still + ["Call wait_plan again."]).joined(separator: " ")
    }

    /// What holds a settled plan that isn't done.
    private func whyStill(_ owner: UUID) -> String {
        let tasks = runTasks(of: owner)
        let unmerged = tasks.filter(\.unmerged).map(\.name)
        let stuck = tasks.filter { $0.state == "stuck" }.map(\.name)
        var why: [String] = []
        if !unmerged.isEmpty { why.append("\(unmerged.joined(separator: " and ")) \(unmerged.count == 1 ? "waits" : "wait") to be merged, with merge_thread or with git and a commit, before what waits on \(unmerged.count == 1 ? "it" : "them") can start") }
        if !stuck.isEmpty { why.append("\(stuck.joined(separator: " and ")) \(stuck.count == 1 ? "is" : "are") stuck, so what waits on \(stuck.count == 1 ? "it" : "them") won't start: tell the user, who can write into its thread to take it up again") }
        if chat(withID: owner)?.planHeld == true { why.append("the user stopped this thread, which holds the plan until it works again") }
        return "Nothing more starts on its own: " + (why.isEmpty ? "no task can start." : why.joined(separator: "; ") + ".")
    }

    /// A thread's last reply: from its conversation in memory, or the store.
    func lastReply(of thread: Chat) -> String? {
        if let conversation = conversations[thread.id], let text = Self.lastText(in: conversation) {
            // A cut one says its number, which its event has.
            guard text.count > OtherThreads.page,
                  let item = conversation.items.last(where: { if case .text = $0 { true } else { false } })?.id,
                  let event = try? context.fetch(FetchDescriptor<Event>(predicate: #Predicate { $0.id == item })).first
            else { return text }
            return OtherThreads.cut(text, to: OtherThreads.page, message: event.seq)
        }
        return OtherThreads.lastReply(of: thread.id, in: context)
    }

    static func lastText(in conversation: Conversation) -> String? {
        for item in conversation.items.reversed() {
            if item.startsTurn { return nil }
            if case .text = item { return item.text?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }
        }
        return nil
    }

    private static func firstLine(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 200 ? String(line.prefix(199)) + "…" : line
    }

    /// Why a turn that didn't end by itself ended: its last note when the turn has one.
    private static func whyStopped(_ conversation: Conversation) -> String {
        for item in conversation.items.reversed() {
            if item.startsTurn { break }
            if case .note(_, let text) = item, !text.isEmpty { return "Stopped: \(firstLine(of: text))" }
        }
        return "Stopped"
    }
}
