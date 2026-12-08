import Foundation
import SwiftData

/// A lead is woken when a thread it opened ends, asks or gets stuck (K-398). A thread whose turn
/// its opener set going, with open_thread or message_thread, owes the opener how that turn ended:
/// done, stopped by the user, or failed. One that goes on by itself at a limit's reset owes nothing
/// yet, one a thread's Stop interrupted nothing, and one stopped with its opener nothing. A lead
/// in its turn hears it in wait_thread; one whose turn is over is sent every end it hasn't heard,
/// with the asks of its threads still waiting on the user, in one message OriCode starts a turn
/// with and never draws, as a plan's owner is (PlanRun.swift). An ask alone wakes a lead once it
/// has waited a minute. A thread working a task of a plan the lead runs is the plan's to tell.
/// Nothing polls: the leads are looked at as a thread's work ends, as an ask's minute is up and as
/// the engine is ready.
extension AppModel {
    /// The threads each lead set going whose end it hasn't heard, by the lead's id.
    private var untoldByLead: [UUID: Set<UUID>] {
        get {
            if let untoldEnds { return untoldEnds }
            let owing = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.untoldEnd != nil }))) ?? []
            let found = owing.reduce(into: [UUID: Set<UUID>]()) { found, chat in
                if let opener = chat.openedBy { found[opener, default: []].insert(chat.id) }
            }
            untoldEnds = found
            return found
        }
        set { untoldEnds = newValue }
    }

    func untold(of lead: UUID) -> Set<UUID> {
        untoldByLead[lead] ?? []
    }

    func owe(_ end: String?, of chat: Chat) {
        guard chat.untoldEnd != end, let lead = chat.openedBy else { return }
        chat.untoldEnd = end
        if end != nil {
            untoldByLead[lead, default: []].insert(chat.id)
        } else {
            untoldByLead[lead]?.remove(chat.id)
            if untoldByLead[lead]?.isEmpty == true { untoldByLead[lead] = nil }
        }
    }

    /// The thread that set it going has heard how it ended, or it works again.
    func heard(_ chat: Chat) {
        owe(nil, of: chat)
    }

    /// Whether its latest turn is its opener's to hear of: a thread of the user's whose turn the
    /// opener set going, not one working a task of a plan the opener runs.
    func reportsToOpener(_ chat: Chat) -> Bool {
        guard chat.agentID == nil, let opener = chat.openedBy, chat.turnFrom == opener else { return false }
        return !projects.contains { $0.tasks.contains { $0.thread == chat.id && $0.owner == opener && $0.state == "working" } }
    }

    /// Whether a thread works as the thread that opened it sees it: its turn, what it left running,
    /// a limit it goes on after or a message queued for a place, and while nothing has stopped or
    /// archived it, a thread it set going that works or waits for its turn, an end of one it hasn't
    /// heard or a task of its plan that ended unheard, each of which will wake it.
    func works(_ chat: Chat) -> Bool {
        if let conversation = conversations[chat.id], conversation.working || conversation.waitingAfterQuit { return true }
        if chat.resumeAt != nil || chat.queuedAt != nil { return true }
        guard chat.agentID == nil, !chat.planHeld, !chat.archived else { return false }
        if !untold(of: chat.id).isEmpty || !unheard(of: chat.id).isEmpty || queues(chat) { return true }
        return conversations.values.contains { $0.chat.openedBy == chat.id && $0.chat.turnFrom == chat.id && $0.chat.agentID == nil && works($0.chat) }
    }

    /// A thread's turn ended: the thread that set it going is owed how, unless it was stopped
    /// too, its Stop interrupted it, or it goes on by itself at a limit's reset.
    func owesEnd(_ id: UUID) {
        guard let conversation = conversations[id], !conversation.running, reportsToOpener(conversation.chat),
              let opener = conversation.chat.openedBy.flatMap(chat(withID:)), !opener.planHeld
        else { return }
        if conversation.endedByItself {
            owe("done", of: conversation.chat)
        } else if stoppedByUser.contains(id) {
            owe("stopped", of: conversation.chat)
        } else if conversation.chat.resumeAt == nil, let why = Self.failure(in: conversation) {
            owe(why, of: conversation.chat)
        }
    }

    /// The user stopped what a thread left working after its turn: an end its opener hasn't heard
    /// is a Stop now.
    func stoppedAfterTurn(_ chat: Chat) {
        if chat.untoldEnd != nil { owe("stopped", of: chat) }
    }

    /// Why a turn that didn't end by itself ended, in a few words; nil when Stop interrupted it.
    private static func failure(in conversation: Conversation) -> String? {
        var note: String?
        for item in conversation.items.reversed() {
            if item.startsTurn { break }
            if case .footer(_, let footer) = item, footer.stopReason == "interrupted" { return nil }
            if note == nil, case .note(_, let text) = item { note = text.split(whereSeparator: \.isNewline).first.map(String.init) }
        }
        if conversation.turnLimit != nil { return "a limit stopped it, and it doesn't go on by itself" }
        return note?.nonEmpty ?? "its turn ended on an error"
    }

    /// Looks at the leads once what is under way has settled, so ends that come together, a
    /// Stop's say, go in one message.
    func wakeLeadsSoon() {
        guard !wakeComing else { return }
        wakeComing = true
        Task {
            wakeComing = false
            wakeLeads()
            // The places the wakes didn't take go to what waits for one.
            runPlans()
        }
    }

    /// The leads a wake is due to but for the ceiling: each whose turn is over, while the engine is
    /// ready, that isn't stopped, archived or in a terminal block, with an end it hasn't heard of a
    /// thread that no longer works or an ask that has waited its minute. The queue counts them
    /// ahead of what it starts (Queued.swift).
    func leadsToWake() -> [(lead: Chat, ended: [Chat], asks: [(thread: Chat, ask: PendingAsk)])] {
        guard engineState == .ready, cutOff.isEmpty else { return [] }
        var leads = Set(untoldByLead.keys)
        let asking = conversations.values.filter { conversation in conversation.waitingAsks.contains { asksDue.contains($0.requestId) } }
        leads.formUnion(asking.compactMap(\.chat.openedBy))
        return leads.compactMap { id in
            guard let lead = chat(withID: id) else {
                untoldByLead[id] = nil
                return nil
            }
            guard lead.agentID == nil, !lead.archived, !lead.planHeld,
                  conversations[id]?.running != true, conversations[id]?.waitingAfterQuit != true, !heldInBlock(lead)
            else { return nil }
            let ended = untold(of: id).compactMap(chat(withID:)).filter { !works($0) }.sorted { $0.title < $1.title }
            let asks = waitingAsks(under: id)
            guard !ended.isEmpty || asks.contains(where: { asksDue.contains($0.ask.requestId) }) else { return nil }
            return (lead, ended, asks)
        }
    }

    /// Each lead a wake is due to is sent all it hasn't heard in one message, while the ceiling has
    /// room. One that can't be yet is looked at again as the next thread's work ends.
    func wakeLeads() {
        for (lead, ended, asks) in leadsToWake() {
            guard conversations.values.count(where: \.running) + startingTasks.count < threadsAtOnce else { return }
            let text = wake(ended, asks, of: lead.id)
            guard whyTooLong(text, for: lead) == nil, send(text, images: [], in: lead, internal: true) else { continue }
            for chat in ended { heard(chat) }
            for (_, ask) in asks {
                asksTold.insert(ask.requestId)
                asksDue.remove(ask.requestId)
            }
            save()
        }
    }

    /// The asks of the threads a lead set going that wait on the user, which it hasn't been told of.
    private func waitingAsks(under lead: UUID) -> [(thread: Chat, ask: PendingAsk)] {
        conversations.values.filter { $0.chat.openedBy == lead && reportsToOpener($0.chat) }
            .flatMap { conversation in
                conversation.waitingAsks.filter { holder(of: $0.requestId) == nil && !asksTold.contains($0.requestId) }.map { (conversation.chat, $0) }
            }
            .sorted { ($0.ask.askedAt, $0.ask.requestId) < ($1.ask.askedAt, $1.ask.requestId) }
    }

    /// What a lead is woken with: each thread that ended with its last reply, as wait_thread gives
    /// it, each ask waiting on the user, and the threads still at work.
    private func wake(_ ended: [Chat], _ asks: [(thread: Chat, ask: PendingAsk)], of lead: UUID) -> String {
        var parts = ended.map { thread in
            let named = "\(thread.title) (id \(thread.id.uuidString))"
            let reply = lastReply(of: thread).map { "Its last reply:\n\n\($0)" } ?? "It gave no reply."
            return switch thread.untoldEnd {
            case "done": "\(named) has ended its turn. \(reply)"
            case "stopped": "The user stopped \(named), so leave it to them. \(reply)"
            default: "\(named) is stuck: \(thread.untoldEnd ?? ""). \(reply)"
            }
        }
        parts += asks.map { thread, ask in
            let what = ask.kind == "question" ? "a question" : ToolSummary.line(for: ask.call, cwd: thread.cwd)
            return "\(thread.title) (id \(thread.id.uuidString)) asks the user: \(what). It waits on them, not on you, and goes on once they answer."
        }
        let asking = Set(asks.map(\.thread.id))
        let still = conversations.values.map(\.chat)
            .filter { $0.openedBy == lead && $0.turnFrom == lead && $0.agentID == nil && !asking.contains($0.id) && works($0) }
            .map(\.title).sorted()
        if !still.isEmpty {
            parts.append("Still working: \(still.joined(separator: ", ")). OriCode wakes you again when \(still.count == 1 ? "it stops" : "they stop").")
        }
        return "[OriCode] Threads you set going have stopped working or wait on the user.\n\n" + parts.joined(separator: "\n\n")
    }

    /// An ask of a thread its opener set going waits on the user: after a minute unanswered it
    /// wakes the opener, which can't answer it but should know its thread waits.
    func timeAsk(_ requestId: String, in chat: Chat) {
        guard holder(of: requestId) == nil, askWakes[requestId] == nil, reportsToOpener(chat) else { return }
        askWakes[requestId] = Task {
            guard (try? await Task.sleep(for: askGrace)) != nil else { return }
            askWakes[requestId] = nil
            asksDue.insert(requestId)
            wakeLeads()
        }
    }

    /// The ask was answered, called off or sent up: its minute is called off with it.
    func askSettled(_ requestId: String) {
        askWakes.removeValue(forKey: requestId)?.cancel()
        asksDue.remove(requestId)
        asksTold.remove(requestId)
    }
}
