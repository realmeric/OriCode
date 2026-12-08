import Foundation
import SwiftData
import Testing
@testable import OriCode

/// A turn the connection to its agent ended is tried again by itself, three times at most with a
/// longer wait before each, working meanwhile to its opener and its plan (K-406).
@MainActor
struct RetryTests {
    private let container: ModelContainer
    private let project: Project

    init() throws {
        container = try TestStore.memory()
        project = Project(name: "alpha", path: "/tmp/alpha")
        container.mainContext.insert(project)
        try container.mainContext.save()
    }

    /// The app on the store, its engine ready; a lead, and a thread the lead set going on "Run the
    /// tests." that works T1 of another thread's plan.
    private func model() -> (AppModel, Chat, Chat, PlanTask) {
        let model = AppModel(container: container)
        model.providers = [.claude]
        model.engineState = .ready
        let lead = Chat(project: project, title: "Lead")
        lead.started = true
        let owner = Chat(project: project, title: "Owner")
        owner.started = true
        let fix = Chat(project: project, title: "Fix")
        fix.started = true
        fix.sessionId = "s"
        fix.openedBy = lead.id
        fix.turnFrom = lead.id
        for chat in [lead, owner, fix] { container.mainContext.insert(chat) }
        let task = PlanTask(number: 1, title: "Fix", doneWhen: "the tests pass")
        task.project = project
        task.owner = owner.id
        task.thread = fix.id
        task.state = "working"
        container.mainContext.insert(task)
        model.save()
        model.conversation(for: fix).userSent("Run the tests.")
        return (model, lead, fix, task)
    }

    private func lost(_ chat: Chat, in model: AppModel, network: Bool = true, saying said: String? = nil, stopReason: String = "error_during_execution") {
        let id = chat.id.uuidString
        if let said { model.route(EngineEvent(name: "text", threadId: id, body: ["event": "text", "delta": .string(said)])) }
        var error: [String: JSON] = ["event": "error", "message": "Couldn't reach Claude. Check the network, then send again."]
        if network { error["network"] = true }
        model.route(EngineEvent(name: "error", threadId: id, body: .object(error)))
        model.route(EngineEvent(name: "turn.done", threadId: id, body: ["event": "turn.done", "stopReason": .string(stopReason)]))
    }

    /// What OriCode started the thread's turns with, oldest first.
    private func wakes(_ chat: Chat) -> [String] {
        ((try? StoredEvent.read(chat.id, from: container.mainContext)) ?? []).filter { $0.kind == "wake" }.compactMap { $0.body?["text"]?.string }
    }

    /// Makes the try due now and lets it go, as the wait's end does.
    private func due(_ chat: Chat, in model: AppModel) {
        chat.resumeAt = .now.addingTimeInterval(-1)
        model.resumeDue()
    }

    private func waits(_ chat: Chat) -> TimeInterval {
        (chat.resumeAt?.timeIntervalSinceNow ?? 0).rounded()
    }

    @Test func aTurnTheNetworkEndedIsTriedThreeTimesThenStops() {
        let (model, lead, fix, task) = model()
        defer { model.resumeTask?.cancel() }
        let conversation = model.conversation(for: fix)
        lost(fix, in: model)
        #expect(fix.retries == 1 && waits(fix) == 30)
        // It works to its opener, its plan and list_threads, and nobody hears it stopped.
        #expect(model.works(fix) && model.works(lead))
        #expect(model.state(of: fix) == "working")
        #expect(model.status(of: fix).state == .working && model.status(of: fix).step?.hasPrefix("Trying again at ") == true)
        #expect(fix.untoldEnd == nil && fix.owesOpener == nil)
        #expect(task.state == "working" && task.note.hasPrefix("Trying again · "))

        // Nothing came back before the connection failed: its message goes again as it was, drawn once.
        due(fix, in: model)
        #expect(fix.resumeAt == nil && conversation.running)
        #expect(wakes(fix) == ["Run the tests."])
        #expect(conversation.items.count { if case .user = $0 { true } else { false } } == 1)
        #expect(task.state == "working" && task.note.isEmpty)

        // It had begun, so the session is told the connection dropped rather than run it all again.
        lost(fix, in: model, saying: "Running the suite.")
        #expect(fix.retries == 2 && waits(fix) == 120)
        due(fix, in: model)
        #expect(wakes(fix).last == AppModel.retryLine)
        lost(fix, in: model)
        #expect(fix.retries == 3 && waits(fix) == 480)
        due(fix, in: model)
        #expect(wakes(fix).count == 3)

        // The last try failed: it stops as a failed turn does.
        lost(fix, in: model)
        #expect(fix.retries == nil && fix.resumeAt == nil)
        #expect(!model.works(fix))
        #expect(fix.untoldEnd == "Couldn't reach Claude. Check the network, then send again.")
        #expect(task.state == "stuck")
    }

    @Test func theTryComesByItselfAtTheEndOfItsWait() async throws {
        let (model, _, fix, _) = model()
        model.retryWaits = [0.05, 0.1, 0.2]
        defer { model.resumeTask?.cancel() }
        lost(fix, in: model)
        #expect(fix.retryAt != nil)
        let end = ContinuousClock.now + .seconds(60)
        while wakes(fix).isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        #expect(wakes(fix) == ["Run the tests."])
        #expect(fix.retryAt == nil)
    }

    @Test func stopCallsTheTriesOff() {
        let (model, _, fix, task) = model()
        defer { model.resumeTask?.cancel() }
        model.selectedProjectID = project.id
        model.selectedChatID = fix.id
        lost(fix, in: model)
        #expect(model.canStop)
        model.stop(in: fix)
        #expect(fix.resumeAt == nil && fix.retries == nil)
        #expect(!model.works(fix))
        #expect(fix.untoldEnd == "stopped")
        #expect(task.state == "stuck" && task.note == AppModel.stoppedByYou)
        model.resumeDue()
        #expect(wakes(fix).isEmpty)
    }

    @Test func nothingWaitsWithoutAFailedConnection() {
        let (model, _, fix, task) = model()
        #expect(model.resumeTask == nil)
        // An error that is the user's to see to ends the turn as it did.
        lost(fix, in: model, network: false)
        #expect(fix.resumeAt == nil && fix.retries == nil && model.resumeTask == nil)
        #expect(task.state == "stuck")
        // And so does a Stop that met a failed connection on its way.
        let (other, _, again, _) = self.model()
        lost(again, in: other, stopReason: "interrupted")
        #expect(again.resumeAt == nil && other.resumeTask == nil)
    }
}
