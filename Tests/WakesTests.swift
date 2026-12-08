import Foundation
import SwiftData
import Testing
@testable import OriCode

/// A lead is woken when a thread it opened ends, asks or gets stuck (K-398): in one message OriCode
/// starts a turn with when its own is over, or in its wait while it works, and never twice.
@MainActor
struct WakesTests {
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
        model.support = FileManager.default.temporaryDirectory.appending(path: "oricode-wakes-\(UUID().uuidString)", directoryHint: .isDirectory)
        model.providers = [.claude]
        model.models = [ModelOption(id: "opus", name: "opus", description: "", efforts: ["low", "high"], fast: false, defaultEffort: nil, ultra: false, ultraBlocked: nil, more: nil, needs: nil)]
        model.engineState = .ready
        return model
    }

    /// A lead whose turn is over, the thread on screen.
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

    /// A thread the opener set going, at work on its first message.
    private func thread(_ title: String, openedBy opener: Chat, model: AppModel) -> Chat {
        let chat = Chat(project: project, title: title, permissionMode: "acceptEdits")
        chat.provider = "claude"
        chat.started = true
        chat.titleIsCustom = true
        chat.openedBy = opener.id
        chat.turnFrom = opener.id
        container.mainContext.insert(chat)
        model.conversation(for: chat).userSent("\(title).")
        return chat
    }

    private func done(_ chat: Chat, _ stopReason: String = "end_turn", replying reply: String? = nil) -> [EngineEvent] {
        (reply.map { [EngineEvent(name: "text", threadId: chat.id.uuidString, body: ["delta": .string($0)])] } ?? [])
            + [EngineEvent(name: "turn.done", threadId: chat.id.uuidString, body: ["stopReason": .string(stopReason)])]
    }

    private func ask(_ requestId: String, in chat: Chat, command: String, model: AppModel) {
        model.route(EngineEvent(name: "ask", threadId: chat.id.uuidString, body: [
            "event": "ask", "requestId": .string(requestId), "kind": "permission", "tool": "Bash", "input": ["command": .string(command)],
        ]))
    }

    /// What OriCode woke the thread with, oldest first.
    private func wakes(_ chat: Chat) -> [String] {
        ((try? StoredEvent.read(chat.id, from: container.mainContext)) ?? []).filter { $0.kind == "wake" }.compactMap { $0.body?["text"]?.string }
    }

    private static let head = "[OriCode] Threads you set going have stopped working or wait on the user.\n\n"

    private static func named(_ chat: Chat) -> String {
        "\(chat.title) (id \(chat.id.uuidString))"
    }

    @Test func aLeadWhoseTurnIsOverIsWokenOnceWithWhatAThreadItSetGoingReplied() throws {
        let (model, lead) = try model()
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        for event in done(rename, replying: "Renamed sum.txt to total.txt.") { model.route(event) }
        #expect(rename.untoldEnd == "done")
        model.wakeLeads()
        let conversation = model.conversation(for: lead)
        #expect(conversation.running)
        // OriCode's own message starts the turn and draws nothing.
        guard case .woke = conversation.items.last else { Issue.record("No woken turn"); return }
        #expect(TranscriptEntry.fold(conversation.items).isEmpty)
        #expect(wakes(lead) == [Self.head + "\(Self.named(rename)) has ended its turn. Its last reply:\n\nRenamed sum.txt to total.txt."])
        #expect(rename.untoldEnd == nil)
        // Its heads settling again and the lead's own turn ending tell it nothing twice.
        model.route(EngineEvent(name: "heads", threadId: rename.id.uuidString, body: ["event": "heads", "heads": []]))
        for event in done(lead, replying: "Merged it.") { model.route(event) }
        model.wakeLeads()
        #expect(wakes(lead).count == 1)
    }

    @Test func aThreadThatFailedOrTheUserStoppedIsStuckAndOneTheLeadStoppedIsNotNews() throws {
        let (model, lead) = try model()
        let build = thread("Build", openedBy: lead, model: model)
        let tests = thread("Tests", openedBy: lead, model: model)
        let docs = thread("Docs", openedBy: lead, model: model)
        model.route(EngineEvent(name: "error", threadId: build.id.uuidString, body: ["event": "error", "message": "Network lost\nretrying gave up"]))
        for event in done(build, "error") { model.route(event) }
        model.stop(in: tests)
        for event in done(tests, "interrupted", replying: "Counting") { model.route(event) }
        _ = try model.stop(docs.id.uuidString, reason: "Not needed.", from: lead.id)
        for event in done(docs, "interrupted", replying: "Writing") { model.route(event) }
        #expect(docs.untoldEnd == nil)
        model.wakeLeads()
        #expect(wakes(lead) == [Self.head + "\(Self.named(build)) is stuck: Network lost. It gave no reply.\n\n"
                + "The user stopped \(Self.named(tests)), so leave it to them. Its last reply:\n\nCounting"])
    }

    @Test func anAskThatWaitsAMinuteOnTheUserWakesTheLeadAndOneAnsweredInTimeDoesnt() async throws {
        let (model, lead) = try model()
        model.askGrace = .milliseconds(100)
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        let tests = thread("Run the tests", openedBy: lead, model: model)
        ask("a1", in: rename, command: "rm sum.txt", model: model)
        ask("a2", in: tests, command: "make test", model: model)
        #expect(Set(model.askWakes.keys) == ["a1", "a2"])
        let timer = try #require(model.askWakes["a2"])
        let asked = try #require(model.conversations[tests.id]?.waitingAsks.first)
        model.answer(asked, in: tests.id, allow: true)
        #expect(timer.isCancelled && model.askWakes["a2"] == nil)
        #expect(wakes(lead).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        let woken = try #require(wakes(lead).first)
        #expect(wakes(lead).count == 1 && model.askWakes.isEmpty)
        #expect(woken.hasPrefix(Self.head + "\(Self.named(rename)) asks the user: "))
        #expect(woken.contains("It waits on them, not on you, and goes on once they answer."))
        #expect(!woken.contains("Run the tests (id"))
    }

    @Test func aLeadInItsTurnHearsInItsWaitAndAtItsEndIsWokenOnceWithEverythingElse() async throws {
        let (model, lead) = try model()
        model.conversation(for: lead).userSent("Do the four things.")
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        let tests = thread("Run the tests", openedBy: lead, model: model)
        let docs = thread("Write the docs", openedBy: lead, model: model)
        let build = thread("Check the build", openedBy: lead, model: model)
        let waiting = Task { try await model.wait(on: rename.id.uuidString, from: lead.id) }
        try await Task.sleep(for: .milliseconds(50))
        for event in done(rename, replying: "Renamed.") { model.route(event) }
        #expect(try await waiting.value["reply"] == "Renamed.")
        #expect(rename.untoldEnd == nil)
        // Two end while it works on, and one asks the user: nothing is sent into its turn.
        for event in done(tests, replying: "Tests pass.") { model.route(event) }
        for event in done(docs, replying: "Docs written.") { model.route(event) }
        ask("b1", in: build, command: "make app", model: model)
        model.wakeLeads()
        #expect(wakes(lead).isEmpty)
        for event in done(lead, replying: "Waiting on the rest.") { model.route(event) }
        model.wakeLeads()
        let woken = wakes(lead)
        #expect(woken.count == 1)
        #expect(woken.first?.hasPrefix(Self.head + "\(Self.named(tests)) has ended its turn. Its last reply:\n\nTests pass.\n\n"
                + "\(Self.named(docs)) has ended its turn. Its last reply:\n\nDocs written.\n\n"
                + "\(Self.named(build)) asks the user: ") == true)
        #expect(woken.first?.contains("Rename sum.txt") == false)
    }

    @Test func aThreadWhoseTurnEndedWhileItsThreadsWorkWorksToItsOpenerUntilItHasHeardThem() async throws {
        let (model, top) = try model()
        let lead = thread("Split the work", openedBy: top, model: model)
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        for event in done(lead, replying: "Opened the rename.") { model.route(event) }
        model.wakeLeads()
        #expect(model.state(of: lead) == "working")
        #expect(wakes(top).isEmpty && wakes(lead).isEmpty)
        // Its opener, waiting on it, is told it waits on what it set going.
        let still = try await model.wait(on: lead.id.uuidString, from: top.id, within: .milliseconds(50))
        #expect(still["state"] == "working" && still["reply"] == nil)
        #expect(still["note"] == "Its turn has ended, but threads it set going still work, and it's woken to hear them when they stop. Call wait_thread again to wait for that.")

        // The thread under it ends: it's woken, and its opener still waits.
        for event in done(rename, replying: "Renamed.") { model.route(event) }
        model.wakeLeads()
        #expect(wakes(lead).count == 1 && wakes(top).isEmpty)
        #expect(model.state(of: lead) == "working")
        // Its woken turn goes on with the work its opener set going, and once it ends the opener
        // hears what it replied then.
        #expect(lead.turnFrom == top.id)
        for event in done(lead, replying: "The rename is done.") { model.route(event) }
        model.wakeLeads()
        #expect(model.state(of: lead) == "idle")
        #expect(wakes(top) == [Self.head + "\(Self.named(lead)) has ended its turn. Its last reply:\n\nThe rename is done."])
    }

    @Test func aLeadTheUserStoppedIsntWokenAndHoldsItsOpenerUpNoLonger() throws {
        let (model, top) = try model()
        let lead = thread("Split the work", openedBy: top, model: model)
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        for event in done(lead, replying: "Opened the rename.") { model.route(event) }
        // The user's Stop on it, its turn over, stops the thread it set going.
        model.stop(in: lead)
        #expect(lead.planHeld)
        for event in done(rename, "interrupted", replying: "Renaming") { model.route(event) }
        model.wakeLeads()
        #expect(wakes(lead).isEmpty && rename.untoldEnd == nil)
        #expect(model.state(of: lead) == "idle")
        #expect(wakes(top) == [Self.head + "The user stopped \(Self.named(lead)), so leave it to them. Its last reply:\n\nOpened the rename."])
    }

    @Test func anEndNobodyHeardWaitsForTheEngineAndOutlivesAQuit() throws {
        let (model, lead) = try model()
        model.engineState = .stopped
        let rename = thread("Rename sum.txt", openedBy: lead, model: model)
        for event in done(rename, replying: "Renamed.") { model.route(event) }
        model.wakeLeads()
        #expect(wakes(lead).isEmpty && rename.untoldEnd == "done")
        try container.mainContext.save()
        // OriCode starts again on the same store, and its engine is ready.
        let again = app()
        #expect(again.works(lead))
        again.wakeLeads()
        #expect(wakes(lead) == [Self.head + "\(Self.named(rename)) has ended its turn. Its last reply:\n\nRenamed."])
        #expect(rename.untoldEnd == nil)
    }
}
