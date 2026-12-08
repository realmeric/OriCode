import Foundation
import SwiftData
import Testing
@testable import OriCode

/// A plan that runs itself (K-297): add_tasks' `run` makes the asking thread its owner, its ready
/// tasks start as threads under it within the ceiling, a task's thread ending its turn makes the
/// task done or stuck, what waits on it starts once it's done and merged, and the owner hears each.
@MainActor
struct PlanRunTests {
    private let container: ModelContainer
    private let project: Project

    init() throws {
        container = try TestStore.memory()
        project = Project(name: "alpha", path: "/tmp/alpha")
        container.mainContext.insert(project)
        try container.mainContext.save()
    }

    /// The app as a launch makes it on the store, its engine ready.
    private func app() -> AppModel {
        let model = AppModel(container: container)
        model.support = FileManager.default.temporaryDirectory.appending(path: "oricode-run-\(UUID().uuidString)", directoryHint: .isDirectory)
        model.providers = [.claude]
        model.models = [ModelOption(id: "opus", name: "opus", description: "", efforts: ["low", "high"], fast: false, defaultEffort: nil, ultra: false, ultraBlocked: nil, more: nil, needs: nil)]
        model.engineState = .ready
        return model
    }

    private func model() throws -> (AppModel, Chat) {
        let model = app()
        let lead = Chat(project: project, title: "Lead", permissionMode: "acceptEdits")
        lead.provider = "claude"
        lead.model = "opus"
        lead.started = true
        container.mainContext.insert(lead)
        try container.mainContext.save()
        model.selectedProjectID = project.id
        model.selectedChatID = lead.id
        return (model, lead)
    }

    private func ask(_ model: AppModel, _ name: String, _ body: [String: JSON] = [:], from chat: Chat) throws -> JSON {
        var body = body
        body["event"] = .string(name)
        return try model.answerPlan(EngineEvent(name: name, threadId: chat.id.uuidString, body: .object(body)), from: chat.id)
    }

    private static let four: JSON = [
        ["title": "Write primes.py", "done": "it prints primes", "message": "Write primes.py.", "effort": "low", "worktree": true],
        ["title": "Write words.sh", "done": "it counts words", "message": "Write words.sh."],
        ["title": "Test primes.py", "done": "its tests pass", "message": "Test primes.py.", "waitsOn": ["T1"]],
        ["title": "Write WORDS.md", "done": "it says what words.sh printed", "message": "Write WORDS.md.", "waitsOn": ["T2"]],
    ]

    private func task(_ name: String) throws -> PlanTask {
        try #require(ProjectPlan(project).task(named: name))
    }

    /// The task's thread, opened under its owner as the runner opens it, with no engine to send to.
    private func opened(_ name: String, in model: AppModel) throws -> Chat {
        let task = try task(name)
        var request = AppModel.ThreadRequest(parent: try #require(task.owner), text: task.brief)
        request.title = task.title
        request.task = task.name
        request.effort = task.effort
        model.startingTasks.remove(task.id)
        let chat = try model.open(model.opening(for: request), request)
        if task.worktree { task.unmerged = true }
        return chat
    }

    private func done(_ chat: Chat, _ stopReason: String = "end_turn", replying reply: String = "Done.") -> [EngineEvent] {
        [EngineEvent(name: "text", threadId: chat.id.uuidString, body: ["delta": .string(reply)]),
         EngineEvent(name: "turn.done", threadId: chat.id.uuidString, body: ["stopReason": .string(stopReason)])]
    }

    private func acts(_ conversation: Conversation) -> [String] {
        conversation.items.compactMap { if case .act(_, _, let text, let hover) = $0 { hover.isEmpty ? text : "\(text) · \(hover)" } else { nil } }
    }

    /// git in `dir`, with no signing and a name of its own.
    @discardableResult
    private func git(_ dir: String, _ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-c", "commit.gpgsign=false", "-c", "user.name=Test", "-c", "user.email=test@example.com"] + args
        process.currentDirectoryURL = URL(filePath: dir)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let read = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
        return String(decoding: read, as: UTF8.self)
    }

    @Test func aTasksModelIsKeptAsItsAgentListsItAndSaidInTheAnswer() throws {
        let (model, lead) = try model()
        model.models = try OpenedThreadsTests.listed(OpenedThreadsTests.claudeList)
        let tasks: JSON = [
            ["title": "Write primes.py", "done": "it prints primes", "message": "Write primes.py.", "model": "claude-sonnet-5-5[1m]"],
            ["title": "Test primes.py", "done": "its tests pass", "message": "Test primes.py.", "model": "fable", "waitsOn": ["T1"]],
            ["title": "Say so", "done": "it's said", "message": "Say so.", "waitsOn": ["T2"]],
        ]
        let added = try ask(model, "plan.add", ["tasks": tasks, "run": true], from: lead)
        #expect(added["added"]?.array?.map { $0["model"]?.string } == ["sonnet", "claude-fable-5-2[1m]", nil])
        #expect(try task("T1").model == "sonnet" && task("T2").model == "claude-fable-5-2[1m]" && task("T3").model == nil)
        #expect(throws: AppModel.Refused.self) {
            try ask(model, "plan.add", ["tasks": [["title": "x", "done": "y", "message": "z", "model": "claude-opus-9"]], "run": true], from: lead)
        }
    }

    /// Waits for what a task the app set going does, as long as a Mac under load needs.
    private func until(_ done: () throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while try !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aPlanThatRunsStartsItsFreeTasksAtOnceUnderTheCeiling() throws {
        UserDefaults.standard.set(6, forKey: AppModel.ceilingKey)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let (model, lead) = try model()
        let added = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        #expect(added["note"]?.string?.hasPrefix("T1 and T2 start now") == true)
        let first = try task("T1")
        #expect(first.owner == lead.id && first.brief == "Write primes.py." && first.effort == "low" && first.worktree)
        #expect(added["added"]?.array?.first?["runBy"]?["id"]?.string == lead.id.uuidString)
        // The two that wait on nothing are starting; the two that wait aren't.
        #expect(model.startingTasks == [first.id, try task("T2").id])

        // Held to one thread at once, only the first starts.
        model.startingTasks = []
        UserDefaults.standard.set(1, forKey: AppModel.ceilingKey)
        model.runPlans()
        #expect(model.startingTasks == [first.id])
    }

    @Test func aTaskToRunIsCheckedAsItsThreadWouldBe() throws {
        let (model, lead) = try model()
        func refusal(_ task: JSON) -> String? {
            do {
                _ = try ask(model, "plan.add", ["tasks": [task], "run": true], from: lead)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        #expect(refusal(["title": "A", "done": "x"]) == "With run, each task needs the first message its thread is sent, in `message`: A has none.")
        #expect(refusal(["title": "A", "done": "x", "message": "go", "effort": "max"]) == "A: opus has no level called max. It has: low, high.")
        #expect(refusal(["title": "A", "done": "x", "message": "go", "agent": "nobody"])?.hasPrefix("A: No agent called nobody") == true)
        #expect(ProjectPlan(project).tasks.isEmpty)
        // Without run nothing of it is needed, and nothing starts.
        _ = try ask(model, "plan.add", ["tasks": [["title": "A", "done": "x"]]], from: lead)
        #expect(try task("T1").owner == nil && model.startingTasks.isEmpty)
    }

    @Test func aTaskDoneStartsWhatWaitedOnItOnceItsWorkIsMergedAndTheOwnerHearsIt() async throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let primes = try opened("T1", in: model)
        let words = try opened("T2", in: model)
        #expect(primes.openedBy == lead.id && primes.effort == "low")
        #expect(model.sendParams(in: primes, text: "hi", images: [])["task"]?["run"] == true)
        // The lead is at work, so it hears in wait_plan.
        let leading = model.conversation(for: lead)
        leading.userSent("Run it")

        for event in done(words, replying: "words.sh printed 12.\nIt counts runs of letters.") { model.route(event) }
        #expect(try task("T2").state == "done")
        #expect(try task("T2").note == "words.sh printed 12.")
        // T4 waited on T2 alone, and T2 worked beside the lead, so T4 starts.
        #expect(model.startingTasks.contains(try task("T4").id))

        for event in done(primes) { model.route(event) }
        #expect(try task("T1").state == "done")
        // T1 worked in a worktree: T3 waits for its work to come in.
        #expect(!model.startingTasks.contains(try task("T3").id))
        #expect(!model.startable(try task("T3")))

        let heard = try await model.waitPlan(from: lead.id)
        #expect(heard["ended"]?.array?.compactMap { $0["id"]?.string } == ["T1", "T2"])
        #expect(heard["ended"]?.array?.first?["merge"] == true)
        #expect(heard["ended"]?.array?.last?["reply"]?.string == "words.sh printed 12.\nIt counts runs of letters.")
        #expect(heard["planDone"] == false)
        #expect(try task("T1").heard && task("T2").heard)

        _ = try await model.merged(["thread": .string(primes.id.uuidString), "unmerged": true, "summary": "1 file, +3 −0"], from: lead.id)
        #expect(try !task("T1").unmerged)
        #expect(model.startingTasks.contains(try task("T3").id))
    }

    @Test func anOwnerThatIsntWorkingIsSentWhatEnded() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        for event in done(words, replying: "12 words.") { model.route(event) }
        let conversation = model.conversation(for: lead)
        #expect(conversation.running)
        // OriCode's own prompt starts the turn and draws nothing: no bubble, no line.
        #expect(!conversation.items.contains { if case .user = $0 { true } else { false } })
        #expect(acts(conversation).isEmpty)
        guard case .woke = conversation.items.last else { Issue.record("No woken turn"); return }
        #expect(TranscriptEntry.fold(conversation.items).isEmpty)
        // The store keeps what was sent, under its own kind, which neither search nor read_thread reads.
        let sent = try #require(StoredEvent.read(lead.id, from: container.mainContext).last { $0.kind == "wake" }?.body?["text"]?.string)
        #expect(sent.hasPrefix("[OriCode] Tasks of the plan you run have ended."))
        #expect(sent.contains("T2 · Write words.sh is done. Its last reply:\n\n12 words."))
        #expect(sent.hasSuffix("Call wait_plan for the rest of the plan."))
        #expect(lead.turnFrom == nil)
        #expect(try task("T2").heard)
    }

    @Test func aLongReplyAnOwnerIsSentSaysWhatWasCutAndItsNumber() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        for event in done(words, replying: String(repeating: "r", count: OtherThreads.page + 5)) { model.route(event) }
        let number = try #require(StoredEvent.read(words.id, from: container.mainContext).last { $0.kind == "text" }?.seq)
        let sent = try #require(StoredEvent.read(lead.id, from: container.mainContext).last { $0.kind == "wake" }?.body?["text"]?.string)
        #expect(sent.contains("r… [5 characters left out; read_thread with message: \(number), from: 12000 gives the rest]"))
    }

    @Test func aTaskStoppedIsStuckStopsWhatWaitsOnItAndIsTakenUpAgainWhenItsThreadIsWrittenInto() async throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        let conversation = model.conversation(for: lead)
        conversation.userSent("Run it")

        // The user's Stop on its composer.
        model.stop(in: words)
        for event in done(words, "interrupted", replying: "Counting") { model.route(event) }
        let stuck = try task("T2")
        #expect(stuck.state == "stuck" && stuck.note == "Stopped by you")
        #expect(!model.startable(try task("T4")))
        conversation.receive(EngineEvent(name: "turn.done", threadId: lead.id.uuidString, body: ["stopReason": "end_turn"]))
        #expect(acts(conversation).contains("Write words.sh stuck · T2 · Stopped by you · T4 waits on it"))
        conversation.userSent("Go on")

        let heard = try await model.waitPlan(from: lead.id)
        #expect(heard["ended"]?.array?.first?["state"] == "stuck")
        #expect(heard["ended"]?.array?.first?["wontStart"] == ["T4"])
        // Its owner is told the Stop was the user's, to leave to them.
        #expect(heard["ended"]?.array?.first?["stoppedByUser"]?.string?.hasPrefix("The user stopped its thread.") == true)

        // The user writes into it, and its turn ending by itself finishes the task.
        #expect(model.send("Count them again", images: [], in: words))
        #expect(try task("T2").state == "working")
        for event in done(words, replying: "12 words.") { model.route(event) }
        #expect(try task("T2").state == "done")
        #expect(model.startingTasks.contains(try task("T4").id))
    }

    @Test func aTaskWhoseTurnLeftACommandRunningIsDoneOnceTheCommandEnds() async throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let words = try opened("T2", in: model)
        let command: JSON = ["event": "heads", "heads": [["id": "b1", "kind": "command", "label": "npm test", "background": true]]]
        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: command))
        for event in done(words, replying: "Started the count.") { model.route(event) }

        // Its turn is over and the command runs on: the task still works, nobody is told, and
        // what waits on it doesn't start.
        #expect(try task("T2").state == "working")
        #expect(model.unheard(of: lead.id).isEmpty)
        #expect(try !model.startable(task("T4")) && !model.startingTasks.contains(task("T4").id))
        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: command))
        #expect(try task("T2").state == "working")

        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: ["event": "heads", "heads": []]))
        #expect(try task("T2").state == "done" && task("T2").note == "Started the count.")
        #expect(model.unheard(of: lead.id).map(\.name) == ["T2"])
        #expect(model.startingTasks.contains(try task("T4").id))
    }

    @Test func aStopOnWhatATasksThreadLeftRunningLeavesItStuck() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let command: JSON = ["event": "heads", "heads": [["id": "b1", "kind": "command", "label": "npm test", "background": true]]]

        // The user's Stop, with the turn over.
        let words = try opened("T2", in: model)
        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: command))
        for event in done(words) { model.route(event) }
        model.stop(in: words)
        #expect(try task("T2").state == "stuck" && task("T2").note == "Stopped by you")
        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: ["event": "heads", "heads": []]))
        #expect(try task("T2").state == "stuck")
        #expect(try !model.startable(task("T4")))

        // stop_thread from the lead.
        let primes = try opened("T1", in: model)
        model.route(EngineEvent(name: "heads", threadId: primes.id.uuidString, body: command))
        for event in done(primes) { model.route(event) }
        _ = try model.stop(primes.id.uuidString, reason: "Enough", from: lead.id)
        #expect(try task("T1").state == "stuck" && task("T1").note == "Stopped")
    }

    @Test func aTaskWhoseLeftoverWorkWentWithTheEngineOrAQuitIsDoneOnceItsBack() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let command: JSON = ["event": "heads", "heads": [["id": "b1", "kind": "command", "label": "npm test", "background": true]]]

        // The engine goes, and the command with it: done once it's back.
        let words = try opened("T2", in: model)
        model.route(EngineEvent(name: "heads", threadId: words.id.uuidString, body: command))
        for event in done(words, replying: "12 words.") { model.route(event) }
        #expect(try task("T2").state == "working")
        model.engineState = .stopped
        model.engineStopped()
        model.engineState = .ready
        model.movePlans()
        #expect(try task("T2").state == "done" && task("T2").note == "12 words.")

        // A quit, with the store all that's left: done at launch.
        let primes = try opened("T1", in: model)
        model.route(EngineEvent(name: "heads", threadId: primes.id.uuidString, body: command))
        for event in done(primes, replying: "Wrote it.") { model.route(event) }
        #expect(try task("T1").state == "working")
        try container.mainContext.save()
        app().movePlans()
        #expect(try task("T1").state == "done" && task("T1").note == "Wrote it.")
    }

    @Test func aTaskALimitStoppedStillWorksGoesOnAtTheResetAndItsOwnerHearsIt() throws {
        UserDefaults.standard.removeObject(forKey: Limit.goOnKey)
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        words.sessionId = "session"
        let resetsAt = Date.now.addingTimeInterval(3600)
        model.route(EngineEvent(name: "limited", threadId: words.id.uuidString,
                                body: ["resetsAt": .number(resetsAt.timeIntervalSince1970 * 1000), "window": "five_hour"]))
        for event in done(words, "stop_sequence", replying: "Counting") { model.route(event) }
        let waiting = try task("T2")
        #expect(waiting.state == "working" && waiting.note == "Limit · \(Limit.time(resetsAt))")

        // The reset comes, the thread goes on by itself, and its owner hears it did.
        words.resumeAt = Date.now.addingTimeInterval(-60)
        model.resumeDue()
        #expect(model.conversation(for: words).running && waiting.note.isEmpty)
        #expect(acts(model.conversation(for: lead)).last == "Write words.sh went on")
        for event in done(words, replying: "12 words.") { model.route(event) }
        #expect(waiting.state == "done")
    }

    @Test func stopOnTheOwnerHoldsItsPlanUntilItWorksAgain() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        model.stop(in: lead)
        #expect(lead.planHeld)
        for event in done(words) { model.route(event) }
        // Nothing more starts, and the lead isn't sent what ended.
        #expect(!model.startingTasks.contains(try task("T4").id))
        #expect(!model.conversation(for: lead).running)
        #expect(!(try task("T2").heard))
        // The user writes to it: the plan goes on.
        #expect(model.send("Carry on", images: [], in: lead))
        #expect(!lead.planHeld)
        #expect(model.startingTasks.contains(try task("T4").id))
    }

    @Test func stopOnTheOwnerHoldsItsPlanAcrossARelaunch() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let words = try opened("T2", in: model)
        model.stop(in: lead)
        model.save()

        let relaunched = app()
        relaunched.movePlans()
        // A turn ending anywhere after the launch, T2's here, neither wakes the lead nor starts T4.
        relaunched.conversation(for: words).userSent("Count them")
        for event in done(words, replying: "12 words.") { relaunched.route(event) }
        #expect(try task("T2").state == "done" && !task("T2").heard)
        #expect(!relaunched.conversation(for: lead).running)
        #expect(relaunched.startingTasks.isEmpty)
        #expect(relaunched.send("Carry on", images: [], in: lead))
        #expect(relaunched.startingTasks.contains(try task("T4").id))
    }

    @Test func aTurnStoppedByAThreadOrThatFailedSaysSoAndTheOwnerThatMergedOrWaitedHasHeardIt() async throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")

        // stop_thread from the lead: the Stop isn't the user's.
        let words = try opened("T2", in: model)
        _ = try model.stop(words.id.uuidString, reason: "Enough", from: lead.id)
        for event in done(words, "interrupted") { model.route(event) }
        #expect(try task("T2").state == "stuck" && task("T2").note == "Stopped")
        #expect(try !task("T2").heard)
        _ = try await model.wait(on: words.id.uuidString, from: lead.id)
        #expect(try task("T2").heard)
        #expect(!model.startable(try task("T4")))

        // A turn that failed: the error is why, and what waits on it doesn't start.
        let primes = try opened("T1", in: model)
        model.route(EngineEvent(name: "error", threadId: primes.id.uuidString, body: ["message": "Claude Code exited: API Error 529 overloaded\nretry later"]))
        model.route(EngineEvent(name: "turn.done", threadId: primes.id.uuidString, body: ["stopReason": "error_during_execution"]))
        #expect(try task("T1").state == "stuck")
        #expect(try task("T1").note == "Stopped: Claude Code exited: API Error 529 overloaded")
        #expect(!model.startable(try task("T3")))

        // A send the engine turned down, taken up again by the user first.
        model.conversation(for: primes).userSent("Try again")
        model.planTurnStarts(in: primes)
        #expect(try task("T1").state == "working")
        model.conversation(for: primes).sendFailed("The engine isn't running.")
        model.turnEnded(primes.id)
        #expect(try task("T1").note == "Stopped: The engine isn't running.")

        // A done task merged by its owner has been heard.
        model.conversation(for: primes).userSent("Once more")
        model.planTurnStarts(in: primes)
        for event in done(primes) { model.route(event) }
        #expect(try task("T1").state == "done" && task("T1").unmerged && !task("T1").heard)
        _ = try await model.merged(["thread": .string(primes.id.uuidString), "unmerged": true, "summary": "1 file, +3 −0"], from: lead.id)
        #expect(try task("T1").heard && !task("T1").unmerged)
    }

    @Test func theEngineGoingStartsNothingAndTellsNobodyUntilItsBack() throws {
        UserDefaults.standard.set(2, forKey: AppModel.ceilingKey)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let (model, lead) = try model()
        let three: JSON = [["title": "A", "done": "x", "message": "Do A."], ["title": "B", "done": "x", "message": "Do B."], ["title": "C", "done": "x", "message": "Do C."]]
        _ = try ask(model, "plan.add", ["tasks": three, "run": true], from: lead)
        #expect(model.startingTasks == [try task("T1").id, try task("T2").id])
        _ = try opened("T1", in: model)
        _ = try opened("T2", in: model)

        // Mid-turn the engine goes: no turn.done, the tasks stuck all the same.
        model.engineState = .stopped
        model.engineStopped()
        #expect(try task("T1").state == "stuck" && task("T2").state == "stuck")
        #expect(try task("T1").note == "Stopped: The engine stopped in the middle of this turn.")
        // The ceiling has room, but nothing starts and the lead isn't sent anything.
        #expect(model.startingTasks.isEmpty)
        #expect(!model.conversation(for: lead).running)
        #expect(try !task("T1").heard)

        model.engineState = .ready
        model.movePlans()
        let sent = try StoredEvent.read(lead.id, from: container.mainContext).last { $0.kind == "wake" }?.body?["text"]?.string ?? ""
        #expect(sent.contains("T1 · A is stuck: Stopped: "))
        #expect(try task("T1").heard && task("T2").heard)
        #expect(model.startingTasks == [try task("T3").id])
    }

    @Test func aDeletedThreadLeavesItsTaskStuckAndADeletedTaskLetsWhatWaitedStart() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let primes = try opened("T1", in: model)
        let words = try opened("T2", in: model)
        for event in done(primes) { model.route(event) }
        #expect(try task("T1").unmerged)

        // Done but not merged: nobody can merge it now.
        model.delete(primes)
        #expect(try task("T1").state == "stuck" && !task("T1").unmerged)
        #expect(try task("T1").note == "Its thread was deleted before its work was merged.")
        // Deleted while it works: it can't end there.
        model.delete(words)
        #expect(try task("T2").state == "stuck" && task("T2").note == "Its thread was deleted before it finished.")
        #expect(!model.startable(try task("T4")))

        // The user deletes T2 on ⌘⇧I, and T4, which waited on it alone, starts.
        model.deleteTask(try task("T2"))
        #expect(model.startingTasks.contains(try task("T4").id))
    }

    @Test func aWaitThatRunsOutSaysWhatIsWorkingAndWhatWaitsForRoom() async throws {
        UserDefaults.standard.set(2, forKey: AppModel.ceilingKey)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let (model, lead) = try model()
        let two: JSON = [["title": "A", "done": "x", "message": "Do A."], ["title": "B", "done": "x", "message": "Do B."]]
        // The lead and a thread working A fill the ceiling of two, so B waits for room.
        let busy = Chat(project: project, title: "A", permissionMode: "acceptEdits")
        container.mainContext.insert(busy)
        model.conversation(for: lead).userSent("Run it")
        model.conversation(for: busy).userSent("Do A.")
        _ = try ask(model, "plan.add", ["tasks": two, "run": true], from: lead)
        #expect(model.startingTasks.isEmpty)
        try task("T1").state = "working"
        try task("T1").thread = busy.id
        let answer = try await model.waitPlan(from: lead.id, within: .milliseconds(20))
        #expect(answer["note"]?.string == "Still working: T1. T2 starts once fewer threads are working than the user allows at once. Call wait_plan again.")
    }

    @Test func aPlanWithNothingLeftToHappenAnswersAtOnce() async throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": [["title": "A", "done": "x", "message": "Do A."]], "run": true], from: lead)
        let a = try opened("T1", in: model)
        model.conversation(for: lead).userSent("Run it")
        for event in done(a) { model.route(event) }
        _ = try await model.waitPlan(from: lead.id)
        // Heard already, and nothing works: the wait doesn't sit five minutes.
        let again = try await model.waitPlan(from: lead.id, within: .seconds(30))
        #expect(again["planDone"] == true)
        #expect(again["note"]?.string == "Every task you run is done. Bring their results together.")
    }

    @Test func aTaskDoneByHandStartsWhatWaitsAtOnceOrOnceItsBranchIsIn() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let primes = try opened("T1", in: model)
        let words = try opened("T2", in: model)

        // Done by hand while its thread still works, and with no worktree: T4 starts at once.
        _ = try ask(model, "plan.update", ["task": "T2", "state": "done"], from: lead)
        #expect(model.conversation(for: words).running)
        #expect(model.startingTasks.contains(try task("T4").id))

        // Its thread worked in a worktree: T3 waits for its branch, and the answer says so.
        primes.worktreeBranch = "oricode/t-primes"
        let held = try ask(model, "plan.update", ["task": "T1", "state": "done"], from: lead)
        #expect(held["held"]?.string == "T1's work is on oricode/t-primes, in its thread's worktree, so T3 waits until it's in your folder: bring it in with merge_thread, or with git and a commit.")
        #expect(!model.startable(try task("T3")))
        // Its owner changed both, so it isn't told of them.
        #expect(try task("T1").heard && task("T2").heard)
    }

    @Test func aTaskItsOwnerWorksItselfIsLeftToIt() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        let leading = model.conversation(for: lead)
        leading.userSent("Run it")
        _ = try ask(model, "plan.update", ["task": "T2", "state": "working"], from: lead)
        for event in done(lead) { model.route(event) }
        #expect(try task("T2").state == "working")

        // Stuck by its own hand: its turn ending doesn't wake it with the news, and its next turn
        // doesn't take the task up again.
        leading.userSent("Go on")
        _ = try ask(model, "plan.update", ["task": "T2", "state": "stuck", "note": "Not yet"], from: lead)
        for event in done(lead) { model.route(event) }
        #expect(!leading.running)
        #expect(model.send("Carry on", images: [], in: lead))
        #expect(try task("T2").state == "stuck")
        for event in done(lead) { model.route(event) }
        #expect(try task("T2").state == "stuck")
    }

    @Test func aTaskSetBackToReadyGoesToItsOldThreadWhileItsThere() throws {
        let (model, lead) = try model()
        _ = try ask(model, "plan.add", ["tasks": Self.four, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let words = try opened("T2", in: model)
        for event in done(words) { model.route(event) }
        #expect(try task("T2").state == "done")

        _ = try ask(model, "plan.update", ["task": "T2", "state": "ready", "note": "Count digits too."], from: lead)
        #expect(try task("T2").thread == words.id && task("T2").state == "working")
        #expect(!model.startingTasks.contains(try task("T2").id))
        let sent = model.conversation(for: words).items.last { if case .user = $0 { true } else { false } }?.text
        #expect(sent == "[OriCode] T2 · Write words.sh is ready again, and comes back to this thread. Take it up from where you left off. Its note: Count digits too.")
        #expect(model.conversation(for: words).running)

        // Reopened on ⌘⇧I, the same.
        for event in done(words) { model.route(event) }
        model.reopenTask(try task("T2"))
        #expect(try task("T2").thread == words.id && task("T2").state == "working")

        // With its thread gone, a new one starts it.
        for event in done(words) { model.route(event) }
        model.delete(words)
        _ = try ask(model, "plan.update", ["task": "T2", "state": "ready"], from: lead)
        #expect(try task("T2").thread == nil)
        #expect(model.startingTasks.contains(try task("T2").id))
    }

    @Test func workMergedWithGitCountsOnceAllOfItIsInTheOwnersHead() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "oricode-landed-\(UUID().uuidString)").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try git(dir, "init", "-q", "-b", "main")
        try "one\n".write(toFile: dir + "/f", atomically: true, encoding: .utf8)
        try git(dir, "add", "f")
        try git(dir, "commit", "-q", "-m", "one")
        project.path = dir
        let (model, lead) = try model()
        // Nothing starts or is sent by itself: what can start is read from startable.
        model.engineState = .starting
        let tasks: JSON = [
            ["title": "Write primes.py", "done": "x", "message": "Write primes.py.", "worktree": true],
            ["title": "Write words.sh", "done": "x", "message": "Write words.sh.", "worktree": true],
            ["title": "Test primes.py", "done": "x", "message": "Test it.", "waitsOn": ["T1"]],
            ["title": "Test words.sh", "done": "x", "message": "Test it.", "waitsOn": ["T2"]],
        ]
        _ = try ask(model, "plan.add", ["tasks": tasks, "run": true], from: lead)
        let leading = model.conversation(for: lead)
        leading.userSent("Run it")
        let primes = try opened("T1", in: model)
        let words = try opened("T2", in: model)
        for event in done(primes) + done(words) { model.route(event) }
        // Their first sends, which had no engine to go to, have failed before one starts.
        func failed() -> Bool { [primes, words].allSatisfy { model.conversation(for: $0).items.contains { $0.text == "Engine stopped." } } }
        try await until(failed)
        try #require(failed())
        try await model.engine.start(nodeOverride: nil)
        for (chat, slug) in [(primes, "t-primes"), (words, "t-words")] {
            let made = try await model.engine.request("worktree.add", ["cwd": .string(dir), "slug": .string(slug), "prefix": "oricode/"])
            chat.cwd = try #require(made["path"]?.string)
            chat.worktreeBranch = try #require(made["branch"]?.string)
            try "\(slug)\n".write(toFile: chat.cwd + "/\(slug)", atomically: true, encoding: .utf8)
            try git(chat.cwd, "add", "-A")
            try git(chat.cwd, "commit", "-q", "-m", slug)
        }
        #expect(try task("T1").unmerged && task("T2").unmerged)

        // Cherry-picked into the owner's folder: it counts at the owner's next plan call.
        try git(dir, "cherry-pick", "oricode/t-primes")
        #expect(!model.startable(try task("T3")))
        _ = try await model.waitPlan(from: lead.id, within: .milliseconds(20))
        #expect(try !task("T1").unmerged)
        #expect(model.startable(try task("T3")))

        // Merged, with a file left uncommitted in its worktree: not all of it is in.
        try git(dir, "merge", "-q", "--no-edit", "oricode/t-words")
        try "late\n".write(toFile: words.cwd + "/late", atomically: true, encoding: .utf8)
        await model.landWork(of: lead.id)
        #expect(try task("T2").unmerged)

        // That committed and merged too, it counts once the owner's turn ends.
        try git(words.cwd, "add", "-A")
        try git(words.cwd, "commit", "-q", "-m", "late")
        try git(dir, "merge", "-q", "--no-edit", "oricode/t-words")
        // Each turn's end below is waited out, so no look at git is left running into the next step.
        for event in done(lead) { model.route(event) }
        try await until { try !task("T2").unmerged }
        #expect(try !task("T2").unmerged)
        #expect(model.startable(try task("T4")))

        // A later turn of its thread that adds nothing leaves it merged, and its owner hears it ended.
        try task("T1").state = "working"
        model.conversation(for: primes).userSent("Look again")
        for event in done(primes) { model.route(event) }
        #expect(try task("T1").unmerged)
        try await until { try !task("T1").unmerged }
        #expect(try !task("T1").unmerged && !task("T1").heard)
        await model.engine.stop()
    }

    @Test func aWaitAnswersWithWhatEndedAndNotTheWholePlan() async throws {
        let (model, lead) = try model()
        model.engineState = .starting
        let twelve = JSON.array((1...12).map { ["title": .string("Write part \($0)"), "done": "x", "message": .string("Write part \($0).")] })
        _ = try ask(model, "plan.add", ["tasks": twelve, "run": true], from: lead)
        model.conversation(for: lead).userSent("Run it")
        let first = try opened("T1", in: model)
        for event in done(first, replying: "Part 1 is written.") { model.route(event) }

        let answer = try await model.waitPlan(from: lead.id)
        #expect(answer.object.map { Set($0.keys) } == ["ended", "planDone"])
        #expect(answer["ended"] == [["id": "T1", "title": "Write part 1", "state": "done", "reply": "Part 1 is written.",
                                     "thread": ["id": .string(first.id.uuidString), "title": "Write part 1"]]])
        #expect(answer["planDone"] == false)
        let said = String(decoding: try answer.data(), as: UTF8.self)
        #expect((2...12).allSatisfy { !said.contains("part \($0)") })
    }

    /// A turn no send started, a message the thread took up after its turn, a new session or a
    /// quit's pickup, takes up the task it was stuck on and lifts a Stop's hold, as a send does;
    /// one a Stop is on its way to doesn't (K-406).
    @Test func aTurnHoweverItStartsTakesUpAStuckTaskAndLiftsAStop() throws {
        let (model, lead) = try model()
        let primes = Chat(project: project, title: "Write primes.py")
        primes.started = true
        primes.planHeld = true
        container.mainContext.insert(primes)
        let task = PlanTask(number: 1, title: "Write primes.py", doneWhen: "it prints primes")
        task.project = project
        task.owner = lead.id
        task.thread = primes.id
        task.state = "stuck"
        container.mainContext.insert(task)
        let started = EngineEvent(name: "turn.started", threadId: primes.id.uuidString, body: ["event": "turn.started", "sessionId": "s"])
        model.interrupting.insert(primes.id)
        model.route(started)
        #expect(task.state == "stuck" && primes.planHeld)
        model.interrupting.remove(primes.id)
        model.route(started)
        #expect(task.state == "working" && !primes.planHeld)
    }
}
