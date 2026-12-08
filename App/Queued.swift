import Foundation
import SwiftData

/// open_thread and message_thread at the ceiling (K-401). With as many threads working as the user
/// allows at once, open_thread still makes its thread, and its worktree when it asks for one, and
/// message_thread to an idle thread still takes its message, and each waits on its thread for a
/// place, kept across a quit. Places go to what waits oldest first, a queued thread and a plan's
/// ready task alike (runPlans), after the leads owed a wake: each wake follows a thread giving its
/// place up, so wakes can't hold the queue for long, and what a lead hears may be what lets it
/// merge and start the rest, so it never waits behind the queue. A queued thread works to the
/// thread that opened it, so wait_thread waits for it, and Stop, the user's or stop_thread's,
/// deleting or archiving it take it out. Nothing polls: the queue moves as a thread's turn ends, as
/// the leads have been looked at and as the engine is ready.
extension AppModel {
    /// What an agent is told of its call when it queues.
    static let queuedOpen = "As many threads work as the user allows at once, so it waits for its turn and starts when a thread stops working. wait_thread waits for it."
    static let queuedMessage = "As many threads work as the user allows at once, so your message waits for its turn and starts the thread when another stops working. wait_thread waits for it."

    /// The threads with a message queued, oldest first.
    func queuedThreads() -> [Chat] {
        if queuedIDs == nil {
            let found = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.queuedAt != nil }))) ?? []
            queuedIDs = Set(found.map(\.id))
        }
        return (queuedIDs ?? []).compactMap(chat(withID:)).filter { $0.queuedAt != nil }
            .sorted { ($0.queuedAt ?? .distantPast, $0.createdAt) < ($1.queuedAt ?? .distantPast, $1.createdAt) }
    }

    /// Whether a thread opened by this one waits for its turn, queued by it.
    func queues(_ chat: Chat) -> Bool {
        queuedThreads().contains { $0.queuedFrom == chat.id && $0.openedBy == chat.id }
    }

    /// Whether a turn an agent sets going may start now: fewer threads working, with a plan's tasks
    /// being started, than the user allows at once, the leads owed a wake counted ahead.
    func hasPlace(wakes: Int? = nil) -> Bool {
        conversations.values.count(where: \.running) + startingTasks.count + (wakes ?? leadsToWake().count) < threadsAtOnce
    }

    /// The message waits on its thread for a place. A thread already queued by the same sender takes
    /// it after the one waiting, as one message. With no sender it's OriCode's own, never drawn.
    func queue(_ text: String, in chat: Chat, from sender: Chat?) {
        _ = queuedThreads()
        chat.queuedText = chat.queuedText.map { "\($0)\n\n\(text)" } ?? text
        chat.queuedFrom = sender?.id
        if chat.queuedAt == nil { chat.queuedAt = .now }
        chat.started = true
        queuedIDs?.insert(chat.id)
        save()
    }

    /// A queued thread's turn starts, its message sent as its sender sent it.
    @discardableResult
    func startQueued(_ chat: Chat) -> Bool {
        guard let text = chat.queuedText,
              send(text, images: [], in: chat, from: chat.queuedFrom.flatMap(self.chat(withID:)), internal: chat.queuedFrom == nil)
        else { return false }
        clearQueued(chat)
        save()
        return true
    }

    /// Out of the queue without starting: whoever waits on it hears, and the thread that opened and
    /// queued it is owed, for the user's Stop, that it was stopped.
    func unqueue(_ chat: Chat, byUser: Bool = false) {
        guard chat.queuedAt != nil else { return }
        let opener = chat.queuedFrom == chat.openedBy ? chat.openedBy.flatMap(self.chat(withID:)) : nil
        clearQueued(chat)
        if byUser, let opener, !opener.planHeld { owe("stopped", of: chat) }
        save()
        workEnded(chat.id)
    }

    private func clearQueued(_ chat: Chat) {
        chat.queuedText = nil
        chat.queuedFrom = nil
        chat.queuedAt = nil
        queuedIDs?.remove(chat.id)
    }
}
