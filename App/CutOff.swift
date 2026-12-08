import Foundation
import SwiftData

/// After OriCode died with threads working, a crash, a forced quit or the Mac going down, one offer
/// to continue them (K-407). While threads work, their ids are kept in a file of the support
/// folder, written off the main thread as the set changes, and a quit takes it away, so a launch
/// that finds it knows the last one died. The mark stays until the offer is answered, so one left
/// unanswered by a quit or another death comes again. The offer names how many, and Continue sends
/// each OriCode's own message, never drawn, through the queue at the ceiling, the threads that
/// lead others last so theirs are working when they look. Until it's answered no plan and no lead
/// moves by itself, and Not Now holds the threads and every thread above them as a Stop on the
/// lead would, so nothing goes on until the user writes to one.
extension AppModel {
    static let cutOffLine = "[OriCode] The Mac or OriCode stopped while you were working, so every command, background job and process you had running is gone. Check where things stand, then go on from where you were."

    /// The mark's writes, in order, off the main thread.
    static let marks = DispatchQueue(label: "com.realmeric.oricode.working", qos: .utility)

    var workingMark: URL {
        support.appending(path: "Working")
    }

    /// Once, as the app boots and before anything works: the threads the last launch left working,
    /// which the mark names. It stays until the offer is answered, and goes now when it names no
    /// thread that still counts.
    func readCutOff() {
        guard !markRead else { return }
        markRead = true
        guard let text = try? String(contentsOf: workingMark, encoding: .utf8) else { return }
        cutOff = text.split(whereSeparator: \.isNewline).compactMap { UUID(uuidString: String($0)) }
            .compactMap(chat(withID:)).filter { !$0.archived && $0.agentID == nil }.map(\.id)
        if cutOff.isEmpty { try? FileManager.default.removeItem(at: workingMark) }
    }

    /// The threads working now go into the mark when they change, from holdWhileWorking, which
    /// runs at every event: the look reads no stored field and allocates nothing while they don't.
    /// An agent's thread is left out as the mark is read. While the offer waits, the mark is its.
    func markWorking() {
        guard markRead, !markLeft, cutOff.isEmpty else { return }
        var count = 0
        let same = conversations.allSatisfy { id, conversation in
            guard conversation.working else { return true }
            count += 1
            return markedWorking.contains(id)
        }
        guard !same || count != markedWorking.count else { return }
        let working = Set(conversations.filter { $0.value.working }.keys)
        markedWorking = working
        let url = workingMark
        let text = working.map(\.uuidString).joined(separator: "\n")
        Self.marks.async {
            if text.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                try? Data(text.utf8).write(to: url, options: .atomic)
            }
        }
    }

    /// OriCode is going: the mark is written no more, and a quit takes it away once any write on
    /// its way is done. `standing` leaves it for the next launch, as the Mac going down does, and
    /// so does an offer still unanswered, whatever kind of quit it is.
    func leaveMark(standing: Bool) {
        markLeft = true
        guard !standing, cutOff.isEmpty else { return }
        let url = workingMark
        Self.marks.sync { try? FileManager.default.removeItem(at: url) }
    }

    /// Continue: each thread is sent the line as a place comes, the threads that lead others
    /// after them. One that can't pick its session back up is left as a Stop leaves it, which its
    /// opener hears, since the rest goes on.
    func continueCutOff() {
        let chats = cutOff.compactMap(chat(withID:))
        answered()
        var at = Date.now
        var stopped: [Chat] = []
        for chat in Self.leadsLast(chats) {
            guard chat.sessionId != nil, agent(for: chat).capabilities.resume, conversations[chat.id]?.running != true else {
                stopped.append(chat)
                continue
            }
            queue(Self.cutOffLine, in: chat, from: nil)
            chat.queuedAt = at
            at = at.addingTimeInterval(0.001)
        }
        for chat in stopped { chat.planHeld = true }
        for chat in stopped {
            if reportsToOpener(chat), chat.openedBy.flatMap(self.chat(withID:))?.planHeld == false { owe("stopped", of: chat) }
            planStoppedAfterTurn(chat, byUser: true)
        }
        save()
        movePlans()
        wakeLeads()
    }

    /// Not Now: nothing goes on. The threads and every thread above them, each one's opener and
    /// the owner of a task it works, and theirs, are held as a Stop on the lead holds them: nothing
    /// is owed to them and nothing wakes them, and a task a thread worked is stuck. Writing to one
    /// lifts its hold, as after any Stop.
    func declineCutOff() {
        let chats = cutOff.compactMap(chat(withID:))
        guard !chats.isEmpty else { return }
        for chat in withAbove(chats) where !chat.archived && conversations[chat.id]?.running != true { chat.planHeld = true }
        answered()
        for chat in chats { planStoppedAfterTurn(chat, byUser: true) }
        save()
        movePlans()
        wakeLeads()
    }

    /// The offer is answered: it goes, and so does its mark, before anything starts.
    private func answered() {
        cutOff = []
        let url = workingMark
        Self.marks.async { try? FileManager.default.removeItem(at: url) }
    }

    /// The threads, and above each its opener and the owner of a task it works, and theirs.
    private func withAbove(_ chats: [Chat]) -> [Chat] {
        let working = projects.flatMap(\.tasks).filter { $0.owner != nil && $0.state == "working" }
        var found = chats
        var seen = Set(chats.map(\.id))
        var next = chats
        while let chat = next.popLast() {
            let above = [chat.openedBy] + working.filter { $0.thread == chat.id }.map(\.owner)
            for id in above.compactMap(\.self) where seen.insert(id).inserted {
                guard let thread = self.chat(withID: id) else { continue }
                found.append(thread)
                next.append(thread)
            }
        }
        return found
    }

    /// The threads in the order they go on: one that opened none of the others first, and a thread
    /// that did after every one below it.
    static func leadsLast(_ chats: [Chat]) -> [Chat] {
        let ids = Set(chats.map(\.id))
        let below = Dictionary(grouping: chats.filter { $0.openedBy.map(ids.contains) == true }) { $0.openedBy! }
        func height(_ chat: Chat, _ seen: Set<UUID> = []) -> Int {
            guard !seen.contains(chat.id), let under = below[chat.id] else { return 0 }
            return 1 + (under.map { height($0, seen.union([chat.id])) }.max() ?? 0)
        }
        return chats.enumerated().sorted { (height($0.element), $0.offset) < (height($1.element), $1.offset) }.map(\.element)
    }
}
