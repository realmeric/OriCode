import SwiftData
import SwiftUI

/// Threads a limit stopped go on by themselves once it resets, when they wait for it: one wait,
/// for the soonest reset, and when it's over every thread that's due is sent the line as a message
/// of its own. The wait counts time the Mac spends asleep, and a reset that came while OriCode was
/// closed is picked up as soon as the engine is ready.
extension AppModel {
    static let limitLineEnd = " has reset. Please continue from where you left off."

    /// What a thread is sent when the limit that stopped it resets.
    static func limitLine(_ window: String?) -> String {
        "The \(Limit.name(of: window))" + limitLineEnd
    }

    /// A thread whose agent can't run waits out of the reckoning, or a reset already past would
    /// wake the Mac every second; a check that finds the agent ready schedules again.
    func scheduleResumes() {
        resumeTask?.cancel()
        let waiting = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.resumeAt != nil }))) ?? []
        guard let soonest = waiting.filter({ agentReady(for: $0) }).compactMap(\.resumeAt).min() else { return }
        // A little past the reset, for a Mac whose clock runs ahead of Claude's.
        let wait = max(soonest.timeIntervalSinceNow + 20, 1)
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.resumeDue()
        }
    }

    func resumeDue() {
        // Starting the engine schedules again.
        guard engineState == .ready else { return }
        let now = Date.now
        let due = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.resumeAt != nil }))) ?? []
        for chat in due where chat.resumeAt.map({ $0.addingTimeInterval(20) <= now }) == true && agentReady(for: chat) {
            let conversation = conversation(for: chat)
            // A thread handed to its agent's CLI in a block goes on there.
            let handedOver = handedOff[chat.id].flatMap { shellBlocks[$0] }?.running == true
            guard !conversation.running, chat.sessionId != nil, !handedOver, agent(for: chat).capabilities.resume else {
                callOffResume(in: chat)
                continue
            }
            Engine.logger.notice("thread \(chat.id.uuidString, privacy: .public) goes on after its limit")
            let line = Self.limitLine(conversation.lastLimitWindow)
            conversation.userSent(line)
            startTurn(in: chat, text: line)
            wentOn(chat)
        }
        scheduleResumes()
    }

    /// A thread waiting on a limit goes on before the reset it was told when the limit has started
    /// over already: a reset the account was granted was used, here (`used`) or in the agent's own
    /// app, which a reading shows as the window that stopped it running to a reset of its own.
    func goOnEarly(_ agent: String, used: Bool = false) {
        let waiting = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.resumeAt != nil }))) ?? []
        var due = false
        for chat in waiting where chat.providerID == agent {
            guard let at = chat.resumeAt, at > .now else { continue }
            if !used {
                guard let usage = usages[agent], let window = Self.window(conversation(for: chat).lastLimitWindow, in: usage),
                      let used = window.used, used < 1, let resetsAt = window.resetsAt, abs(resetsAt.timeIntervalSince(at)) > 120
                else { continue }
            }
            // As though the reset were past, the margin resumeDue waits for included.
            chat.resumeAt = .now.addingTimeInterval(-20)
            due = true
        }
        if due { resumeDue() }
    }

    /// The window a limit names in the plan's usage. Claude's weekly limit for the models extra
    /// usage covers is the one model's week the usage names.
    static func window(_ id: String?, in usage: PlanUsage) -> PlanUsage.Window? {
        guard let id else { return nil }
        if id == "seven_day_overage_included" {
            let scoped = usage.windows.filter { $0.id.hasPrefix("model:") }
            return scoped.count == 1 ? scoped[0] : nil
        }
        return usage.windows.first { $0.id == id }
    }

    /// The limit card's toggle: its thread waits for its limit to reset, a weekly one too, or no
    /// longer does. `thread` is the card's own, the open one when nil.
    func goOn(_ on: Bool, at resetsAt: Date, in thread: UUID? = nil) {
        guard let chat = thread == nil ? chat : thread.flatMap(chat(withID:)) else { return }
        let conversation = conversation(for: chat)
        guard on else {
            callOffResume(in: chat)
            return scheduleResumes()
        }
        withAnimation(Motion.fade) { conversation.resume(at: resetsAt) }
        // A first turn whose opener was told it stopped waits again, and the opener is told so.
        if chat.openedBy != nil, chat.owesOpener == false, !conversation.running, conversation.turnsEnded == 1,
           conversation.turnLimit != nil, agent(for: chat).capabilities.resume {
            chat.owesOpener = true
            tellOpener(of: chat)
        }
        scheduleResumes()
    }

    /// A wait for a limit to reset is called off: on the limit card, by Continue in, or at the
    /// reset for a thread that can't go on. An opener told the thread waits is told it stopped.
    func callOffResume(in chat: Chat) {
        let conversation = conversation(for: chat)
        let waited = chat.resumeAt != nil
        withAnimation(Motion.fade) { conversation.cancelResume() }
        if waited, chat.owesOpener == true, !conversation.running, conversation.turnsEnded > 0 { tellOpener(of: chat, stopped: true) }
        // A thread waiting on the reset won't go on now: it's stuck, and its opener hears, as does
        // the owner of a run task it works.
        if waited, !conversation.running { turnEnded(chat.id) }
    }
}
