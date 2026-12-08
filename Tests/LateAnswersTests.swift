import Foundation
import SwiftData
import Testing
@testable import OriCode

/// An ask of OriCode's own tools answered after its call went on (K-404): the card stays up through
/// the turn's end, and what the engine says the thread is told reaches it in its turn or in one
/// OriCode starts, with nothing new drawn.
@MainActor
struct LateAnswersTests {
    private let container: ModelContainer
    private let project: Project

    init() throws {
        container = try TestStore.memory()
        project = Project(name: "alpha", path: "/tmp/alpha")
        container.mainContext.insert(project)
        try container.mainContext.save()
    }

    /// The app with its engine ready, and a thread whose turn asked to loosen its mode.
    private func model() throws -> (AppModel, Chat) {
        let model = AppModel(container: container)
        model.support = FileManager.default.temporaryDirectory.appending(path: "oricode-late-\(UUID().uuidString)", directoryHint: .isDirectory)
        model.providers = [.claude]
        model.engineState = .ready
        let chat = Chat(project: project, title: "Build", permissionMode: "acceptEdits")
        chat.provider = "claude"
        chat.started = true
        chat.titleIsCustom = true
        container.mainContext.insert(chat)
        try container.mainContext.save()
        model.selectedProjectID = project.id
        model.selectedChatID = chat.id
        model.conversation(for: chat).userSent("Build it.")
        model.route(EngineEvent(name: "ask", threadId: chat.id.uuidString, body: [
            "event": "ask", "requestId": "r1", "kind": "permission", "tool": "OriCode",
            "input": ["change": "Set this thread's permission mode to Don't ask", "reason": "To build unasked."],
        ]))
        return (model, chat)
    }

    private func route(_ name: String, in chat: Chat, _ body: [String: JSON] = [:], model: AppModel) {
        var body = body
        body["event"] = .string(name)
        model.route(EngineEvent(name: name, threadId: chat.id.uuidString, body: .object(body)))
    }

    private func turnEnds(_ chat: Chat, _ stopReason: String = "end_turn", waiting: Int = 0, model: AppModel) {
        route("turn.done", in: chat, ["stopReason": .string(stopReason), "durationMs": 10, "costUSD": 0, "waiting": .number(Double(waiting))], model: model)
    }

    private func users(_ conversation: Conversation) -> Int {
        conversation.items.count(where: { if case .user = $0 { true } else { false } })
    }

    private static let allowed = "[OriCode] The user allowed what you asked earlier, and it's done: Set this thread's permission mode to Don't ask."

    @Test func theCardStaysUpThroughTheTurnsEndAndALateAnswerStartsATurnThatDrawsNothing() throws {
        let (model, chat) = try model()
        let conversation = model.conversation(for: chat)
        turnEnds(chat, model: model)
        #expect(!conversation.running)
        #expect(conversation.waitingAsk?.requestId == "r1")

        route("answer", in: chat, ["requestId": "r1", "allow": true], model: model)
        route("ask.heard", in: chat, ["requestId": "r1", "text": .string(Self.allowed)], model: model)
        #expect(conversation.running)
        #expect(users(conversation) == 1)
        guard case .woke = conversation.items.last else { Issue.record("No woken turn"); return }
        let sent = try #require(StoredEvent.read(chat.id, from: container.mainContext).last { $0.kind == "wake" }?.body?["text"]?.string)
        #expect(sent == Self.allowed)
        #expect(model.lateAnswers.isEmpty)
    }

    @Test func aLateAnswerInARunningTurnIsTakenAtItsNextStepAndDrawsNothing() throws {
        let (model, chat) = try model()
        let conversation = model.conversation(for: chat)
        let denied = "[OriCode] The user didn't allow what you asked earlier: Set this thread's permission mode to Don't ask. Don't ask again unless they tell you to."
        route("ask.heard", in: chat, ["requestId": "r1", "text": .string(denied)], model: model)
        let message = try #require(conversation.waiting.first)
        #expect(message.unseen && message.text == denied)
        route("message.taken", in: chat, ["messageId": .string(message.id.uuidString)], model: model)
        #expect(conversation.waiting.isEmpty)
        #expect(users(conversation) == 1)

        // One the turn ended before taking starts the next turn as OriCode's own.
        route("ask.heard", in: chat, ["requestId": "r2", "text": .string(denied)], model: model)
        let next = try #require(conversation.waiting.first)
        turnEnds(chat, waiting: 1, model: model)
        #expect(conversation.running)
        route("message.taken", in: chat, ["messageId": .string(next.id.uuidString), "newTurn": true], model: model)
        #expect(users(conversation) == 1)
        guard case .woke = conversation.items.last else { Issue.record("No woken turn"); return }

        // Handed back by a Stop, it goes nowhere: not to the composer.
        route("ask.heard", in: chat, ["requestId": "r3", "text": .string(denied)], model: model)
        let third = try #require(conversation.waiting.first)
        route("message.cancelled", in: chat, ["messageId": .string(third.id.uuidString)], model: model)
        #expect(conversation.waiting.isEmpty && conversation.returning.isEmpty)
    }

    @Test func aLateAnswerThatCantGoYetWaitsForATurnsEndAndStopDropsIt() throws {
        let (model, chat) = try model()
        let conversation = model.conversation(for: chat)
        turnEnds(chat, model: model)
        model.engineState = .starting
        route("ask.heard", in: chat, ["requestId": "r1", "text": .string(Self.allowed)], model: model)
        #expect(!conversation.running)
        #expect(model.lateAnswers[chat.id] == [Self.allowed])

        // Another thread's turn ends with the engine back: it goes then.
        model.engineState = .ready
        let other = Chat(project: project, title: "Other", permissionMode: "default")
        other.provider = "claude"
        other.started = true
        container.mainContext.insert(other)
        model.conversation(for: other).userSent("Go.")
        turnEnds(other, model: model)
        #expect(conversation.running)
        #expect(model.lateAnswers.isEmpty)

        // Held while the engine was away, then the thread is stopped: nothing is sent.
        model.engineState = .starting
        route("ask.heard", in: chat, ["requestId": "r2", "text": .string(Self.allowed)], model: model)
        turnEnds(chat, "interrupted", model: model)
        model.engineState = .ready
        model.conversation(for: other).userSent("Again.")
        turnEnds(other, model: model)
        #expect(!conversation.running)
        #expect(model.lateAnswers.isEmpty)
    }
}
