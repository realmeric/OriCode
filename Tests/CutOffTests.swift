import Foundation
import SwiftData
import Testing
@testable import OriCode

/// After OriCode died with threads working, one offer to continue them; a quit is no death, and
/// declined or left alone nothing goes on (K-407).
@MainActor
struct CutOffTests {
    private let container: ModelContainer
    private let project: Project
    private let support = FileManager.default.temporaryDirectory.appending(path: "oricode-cutoff-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        container = try TestStore.memory()
        project = Project(name: "alpha", path: "/tmp/alpha")
        container.mainContext.insert(project)
        try container.mainContext.save()
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    /// A launch of the app on the store and the support folder, its mark read and its engine ready.
    private func launch() -> AppModel {
        let model = AppModel(container: container)
        model.support = support
        model.providers = [.claude]
        model.engineState = .ready
        model.readCutOff()
        return model
    }

    private func thread(_ title: String, openedBy opener: Chat? = nil) -> Chat {
        let chat = Chat(project: project, title: title)
        chat.started = true
        chat.titleIsCustom = true
        chat.sessionId = "s-\(title)"
        chat.openedBy = opener?.id
        chat.turnFrom = opener?.id
        container.mainContext.insert(chat)
        return chat
    }

    /// The threads at work in the launch, as the mark has them once its writes are done.
    private func working(_ chats: [Chat], in model: AppModel) {
        for chat in chats { model.conversation(for: chat).userSent("\(chat.title).") }
        model.save()
        model.holdWhileWorking()
        AppModel.marks.sync {}
    }

    private var marked: Bool {
        FileManager.default.fileExists(atPath: support.appending(path: "Working").path)
    }

    private func wakes(_ chat: Chat) -> [String] {
        ((try? StoredEvent.read(chat.id, from: container.mainContext)) ?? []).filter { $0.kind == "wake" }.compactMap { $0.body?["text"]?.string }
    }

    @Test func aCrashOffersTheThreadsThatWorkedAndContinueSendsLeadsLast() {
        let first = launch()
        let lead = thread("Lead")
        let parts = (1...first.threadsAtOnce).map { thread("Part \($0)", openedBy: lead) }
        let idle = thread("Idle")
        working([lead] + parts, in: first)
        #expect(marked)

        // No quit came: the next launch finds the mark and offers what worked.
        let next = launch()
        #expect(Set(next.cutOff) == Set(([lead] + parts).map(\.id)))
        #expect(!next.cutOff.contains(idle.id))
        // Until it's answered, nothing goes on by itself, and the mark stays the offer's.
        next.runPlans()
        next.wakeLeads()
        next.holdWhileWorking()
        AppModel.marks.sync {}
        #expect(([lead] + parts).allSatisfy { wakes($0).isEmpty })
        #expect(marked)

        next.continueCutOff()
        AppModel.marks.sync {}
        #expect(next.cutOff.isEmpty)
        // The offer's mark went; it names what works since the answer, the parts and not the lead
        // still waiting for its place.
        let mark = (try? String(contentsOf: support.appending(path: "Working"), encoding: .utf8)) ?? ""
        #expect(!mark.contains(lead.id.uuidString))
        // As many as the ceiling allows go on now, the lead last, still waiting for a place.
        #expect(parts.allSatisfy { next.conversation(for: $0).running && wakes($0) == [AppModel.cutOffLine] })
        #expect(lead.queuedAt != nil && wakes(lead).isEmpty)
        #expect(next.works(lead))
        // OriCode's own message, drawn nowhere; the turn stays the lead's to hear of.
        #expect(parts.allSatisfy { part in next.conversation(for: part).items.count { if case .user = $0 { true } else { false } } == 1 })
        #expect(parts.allSatisfy { $0.turnFrom == lead.id })
        #expect(AppModel.leadsLast([lead] + parts).last?.id == lead.id)
    }

    @Test func aQuitIsNotACrash() {
        let first = launch()
        let build = thread("Build")
        working([build], in: first)
        first.markCutOffTurns()
        #expect(!marked)
        #expect(build.quitMidTurn)
        #expect(launch().cutOff.isEmpty)
    }

    @Test func theMacGoingDownIsOne() {
        let first = launch()
        let build = thread("Build")
        working([build], in: first)
        first.poweringOff = true
        first.markCutOffTurns()
        #expect(marked)
        #expect(!build.quitMidTurn)
        #expect(launch().cutOff == [build.id])
    }

    @Test func anOfferLeftUnansweredComesAgain() {
        let first = launch()
        let build = thread("Build")
        working([build], in: first)
        let next = launch()
        #expect(next.cutOff == [build.id])
        next.cutOffAside = true
        next.markCutOffTurns()
        #expect(marked)
        let again = launch()
        #expect(again.cutOff == [build.id])
        // Answered, it's gone, and a quit after it leaves nothing to offer.
        again.declineCutOff()
        AppModel.marks.sync {}
        #expect(!marked)
        again.markCutOffTurns()
        #expect(launch().cutOff.isEmpty)
    }

    /// The owner and the lead above two cut-off threads had ended their turns to be woken: Not Now
    /// wakes neither, and holds both until the user writes to one.
    @Test func notNowWakesNothingAboveTheThreads() throws {
        let first = launch()
        let owner = thread("Owner")
        let lead = thread("Lead")
        let part = thread("Part", openedBy: lead)
        let build = thread("Build")
        let task = PlanTask(number: 1, title: "Build", doneWhen: "it builds")
        task.project = project
        task.owner = owner.id
        task.thread = build.id
        task.state = "working"
        container.mainContext.insert(task)
        working([part, build], in: first)

        let next = launch()
        next.movePlans()
        next.declineCutOff()
        next.wakeLeads()
        #expect(wakes(owner).isEmpty && wakes(lead).isEmpty)
        #expect(!next.conversation(for: owner).running && !next.conversation(for: lead).running)
        #expect(next.leadsToWake().isEmpty)
        #expect(owner.planHeld && lead.planHeld && part.planHeld && build.planHeld)
        #expect(part.untoldEnd == nil)
        #expect(task.state == "stuck" && task.note == AppModel.stoppedByYou)
        // A message of the user's to the lead lifts its hold, as after any Stop.
        #expect(next.send("Where were we?", images: [], in: lead))
        #expect(!lead.planHeld && owner.planHeld)
    }

    @Test func declinedNothingGoesOnAndATaskItWorkedIsStuck() {
        let first = launch()
        let owner = thread("Owner")
        let build = thread("Build")
        let task = PlanTask(number: 1, title: "Build", doneWhen: "it builds")
        task.project = project
        task.owner = owner.id
        task.thread = build.id
        task.state = "working"
        container.mainContext.insert(task)
        working([build], in: first)

        let next = launch()
        // The plan is looked at as the engine is ready, and doesn't take the cut-off turn as done.
        next.movePlans()
        #expect(task.state == "working")
        next.declineCutOff()
        #expect(next.cutOff.isEmpty)
        #expect(wakes(build).isEmpty && build.queuedAt == nil && build.planHeld)
        #expect(task.state == "stuck" && task.note == AppModel.stoppedByYou)
    }

    /// What the card adds to a launch: the mark's read, absent as after a quit and naming fourteen
    /// threads as after the crash of 2026-11-14, and the mark's look at each event of a stream.
    @Test func whatItCostsAtLaunchAndInAStream() {
        let clock = ContinuousClock()
        let quit = AppModel(container: container)
        quit.support = support
        let none = clock.measure { quit.readCutOff() }
        let first = launch()
        let threads = (1...14).map { thread("Thread \($0)") }
        working(threads, in: first)
        let crash = AppModel(container: container)
        crash.support = support
        let fourteen = clock.measure { crash.readCutOff() }
        #expect(crash.cutOff.count == 14)
        let events = clock.measure { for _ in 0..<1000 { first.holdWhileWorking() } }
        // The same events without the mark, as before this card.
        first.markLeft = true
        let before = clock.measure { for _ in 0..<1000 { first.holdWhileWorking() } }
        print("K-407 launch: no mark \(none), fourteen threads \(fourteen); 1000 events with 14 working \(events), without the mark \(before)")
    }
}
