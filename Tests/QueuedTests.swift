import Foundation
import SwiftData
import Testing
@testable import OriCode

/// open_thread and message_thread at the ceiling (K-401): the thread is made or the message taken,
/// and it waits on its thread for a place, oldest first and in turn with a plan's tasks, across a
/// quit, until a Stop, a delete or an archive takes it out.
@MainActor
struct QueuedTests {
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
        model.support = FileManager.default.temporaryDirectory.appending(path: "oricode-queued-\(UUID().uuidString)", directoryHint: .isDirectory)
        model.providers = [.claude]
        model.models = [ModelOption(id: "opus", name: "opus", description: "", efforts: ["low", "high"], fast: false, defaultEffort: nil, ultra: false, ultraBlocked: nil, more: nil, needs: nil)]
        model.engineState = .ready
        model.selectedProjectID = project.id
        return model
    }

    private func thread(_ title: String) throws -> Chat {
        let chat = Chat(project: project, title: title, permissionMode: "acceptEdits")
        chat.provider = "claude"
        chat.model = "opus"
        chat.started = true
        chat.titleIsCustom = true
        container.mainContext.insert(chat)
        try container.mainContext.save()
        return chat
    }

    /// open_thread as the tool asks for it, with no worktree to wait on.
    private func open(_ title: String, in model: AppModel, from lead: Chat) throws -> (Chat, JSON) {
        let request = AppModel.ThreadRequest(["title": .string(title), "text": .string("Do \(title)."), "reason": "r"], from: lead.id)
        let opening = try model.opening(for: request, ceiling: !request.queues)
        let chat = try model.open(opening, request)
        return (chat, AppModel.made(chat, on: opening.agent, opening))
    }

    private func done(_ chat: Chat, in model: AppModel) {
        model.route(EngineEvent(name: "text", threadId: chat.id.uuidString, body: ["delta": "Done."]))
        model.route(EngineEvent(name: "turn.done", threadId: chat.id.uuidString, body: ["stopReason": "end_turn"]))
    }

    private func running(_ chat: Chat, in model: AppModel) -> Bool {
        model.conversations[chat.id]?.running == true
    }

    private func ceiling(_ n: Int) {
        UserDefaults.standard.set(n, forKey: AppModel.ceilingKey)
    }

    @Test func atTheCeilingAnOpenIsMadeAndAMessageTakenAndEachStartsOldestFirstInTurnWithAPlansTasks() throws {
        ceiling(2)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        let busy = try thread("Busy")
        let idle = try thread("Idle")
        model.conversation(for: lead).userSent("Split it up")
        #expect(model.send("Work", images: [], in: busy))

        let (first, made) = try open("First", in: model, from: lead)
        #expect(made["queued"] == true && made["id"]?.string == first.id.uuidString)
        #expect(made["note"]?.string == AppModel.queuedOpen)
        #expect(!running(first, in: model) && first.queuedFrom == lead.id && first.started)
        _ = try model.answerPlan(EngineEvent(name: "plan.add", threadId: lead.id.uuidString, body: ["event": "plan.add", "run": true, "tasks": [["title": "Task", "done": "x", "message": "Do the task."]]]), from: lead.id)
        let task = try #require(ProjectPlan(project).task(named: "T1"))
        #expect(model.startingTasks.isEmpty)
        let message = try model.message(idle.id.uuidString, text: "Update the README", reason: "r", from: lead.id)
        #expect(message["queued"] == true && message["note"]?.string == AppModel.queuedMessage)
        #expect(!running(idle, in: model) && idle.queuedText == "Update the README")
        // The queued threads count as working to their opener and not toward the ceiling.
        #expect(model.works(first) && model.state(of: idle) == "queued")
        #expect(model.conversations.values.count(where: \.running) == 2)

        // A place: the oldest, the open, starts as its sender sent it.
        done(busy, in: model)
        #expect(running(first, in: model) && first.queuedAt == nil && first.turnFrom == lead.id)
        #expect(model.conversations[first.id]?.items.contains { if case .user(_, let text, _, _) = $0 { text == "Do First." } else { false } } == true)
        #expect(model.startingTasks.isEmpty && !running(idle, in: model))
        // Then the plan's task, added before the message.
        done(first, in: model)
        #expect(model.startingTasks == [task.id] && !running(idle, in: model))
        model.startingTasks = []
        var request = AppModel.ThreadRequest(parent: lead.id, text: task.brief)
        request.task = task.name
        let worker = try model.open(model.opening(for: request), request)
        done(worker, in: model)
        // Then the message.
        #expect(running(idle, in: model) && idle.turnFrom == lead.id)
    }

    @Test func aQueuedThreadIsStoppedOrDeletedBeforeItStartsAndWhoeverWaitsHears() async throws {
        ceiling(1)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        model.conversation(for: lead).userSent("Split it up")
        let (first, _) = try open("First", in: model, from: lead)
        let (second, _) = try open("Second", in: model, from: lead)
        let (third, _) = try open("Third", in: model, from: lead)
        #expect(model.queuedThreads().map(\.id) == [first.id, second.id, third.id])
        #expect(model.status(of: first).state == .queued && model.status(of: first).word == "Queued" && model.onOverview(first))

        let waited = try await model.wait(on: first.id.uuidString, from: lead.id, within: .milliseconds(50))
        #expect(waited["state"] == "queued" && waited["finished"] == nil && waited["reply"] == nil)
        #expect(waited["note"]?.string?.hasPrefix("It's queued") == true)

        // The user's Stop takes it out, and its opener is owed that it was stopped.
        let waiting = Task { try await model.wait(on: first.id.uuidString, from: lead.id) }
        try await Task.sleep(for: .milliseconds(50))
        model.stop(in: first)
        #expect(first.queuedAt == nil && first.untoldEnd == "stopped" && !running(first, in: model))
        // The wait hears it, and has told the lead.
        #expect(try await waiting.value["state"] == "idle")
        #expect(first.untoldEnd == nil)
        // stop_thread from the lead takes one out too.
        #expect(try model.stop(second.id.uuidString, reason: "Not needed", from: lead.id)["stopped"] == true)
        #expect(second.queuedAt == nil && second.untoldEnd == nil)
        // Deleted, it leaves the queue.
        model.delete(third)
        #expect(model.queuedThreads().isEmpty)

        // A place: nothing taken out starts.
        done(lead, in: model)
        #expect(!running(first, in: model) && !running(second, in: model))
    }

    @Test func stopOnTheOpenerTakesOutWhatItQueued() throws {
        ceiling(1)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        model.conversation(for: lead).userSent("Split it up")
        let (first, _) = try open("First", in: model, from: lead)
        model.stop(in: lead)
        #expect(first.queuedAt == nil)
    }

    @Test func theQueueOutlivesAQuitAndStartsInTurnOnceTheEngineIsReady() throws {
        ceiling(1)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        model.conversation(for: lead).userSent("Split it up")
        let (first, _) = try open("First", in: model, from: lead)
        let (second, _) = try open("Second", in: model, from: lead)
        try container.mainContext.save()

        let relaunched = app()
        relaunched.engineState = .starting
        relaunched.movePlans()
        #expect(relaunched.queuedThreads().map(\.id) == [first.id, second.id])
        #expect(!running(first, in: relaunched))
        relaunched.engineState = .ready
        relaunched.movePlans()
        // One place, one thread: the other waits for it.
        #expect(running(first, in: relaunched) && !running(second, in: relaunched))
        #expect(second.queuedAt != nil)
    }

    @Test func aLeadOwedAWakeTakesThePlaceAheadOfTheQueue() throws {
        ceiling(2)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        let busy = try thread("Busy")
        model.conversation(for: lead).userSent("Split it up")
        let (first, _) = try open("First", in: model, from: lead)
        #expect(running(first, in: model))
        #expect(model.send("Work", images: [], in: busy))
        let (second, made) = try open("Second", in: model, from: lead)
        #expect(made["queued"] == true)
        // The lead ends its turn to be woken, and the thread it opened ends.
        done(lead, in: model)
        #expect(!running(second, in: model))
        done(first, in: model)
        #expect(model.leadsToWake().map(\.lead.id) == [lead.id])
        #expect(!running(second, in: model))
        model.wakeLeads()
        #expect(running(lead, in: model) && !running(second, in: model))
    }

    @Test func theUsersOwnSendIntoAQueuedThreadStartsItsMessageFirst() throws {
        ceiling(1)
        defer { UserDefaults.standard.removeObject(forKey: AppModel.ceilingKey) }
        let model = app()
        let lead = try thread("Lead")
        model.conversation(for: lead).userSent("Split it up")
        let (first, _) = try open("First", in: model, from: lead)
        #expect(model.send("And add tests", in: first, takingAttachments: false))
        #expect(running(first, in: model) && first.queuedAt == nil && first.turnFrom == lead.id)
    }
}
