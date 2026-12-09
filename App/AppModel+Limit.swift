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
        guard let soonest = waiting.filter({ agentReady(for: $0) }).compactMap(Self.due(of:)).min() else { return }
        let wait = max(soonest.timeIntervalSinceNow, 0)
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
        for chat in due where Self.due(of: chat).map({ $0 <= now }) == true && agentReady(for: chat) {
            let conversation = conversation(for: chat)
            // A thread handed to its agent's CLI in a block goes on there.
            let handedOver = handedOff[chat.id].flatMap { shellBlocks[$0] }?.running == true
            if chat.retries != nil {
                if conversation.running || handedOver || !tryAgain(chat) { callOffResume(in: chat) }
                continue
            }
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

    /// When a waiting thread is due: a little past a limit's reset, for a Mac whose clock runs ahead
    /// of the agent's, and a try after a failed connection at its time.
    static func due(of chat: Chat) -> Date? {
        chat.resumeAt?.addingTimeInterval(chat.retries == nil ? 20 : 0)
    }

    static let retryLine = "The connection dropped. Please continue from where you left off."

    /// A turn the connection to its agent ended, not a Stop, waits and is tried again, three times
    /// at most, each after a longer wait than the last (K-406). It works meanwhile to its opener and
    /// its plan, as a limit's wait does, and once the last try fails it stops as any failed turn.
    func tryAgainLater(_ chat: Chat, after event: EngineEvent) {
        let conversation = conversation(for: chat)
        let tries = chat.retries ?? 0
        guard conversation.lostConnection, !conversation.running, event.body["stopReason"]?.string != "interrupted",
              !interrupting.contains(chat.id), tries < retryWaits.count, retryText(for: chat) != nil
        else {
            // Only a count that's there is cleared: nil written over nil leaves the turn's end unsaved.
            if chat.retries != nil { conversation.cancelResume() }
            return
        }
        chat.retries = tries + 1
        conversation.resume(at: .now.addingTimeInterval(retryWaits[tries]))
        scheduleResumes()
    }

    /// What a turn the network ended is sent again with: its message as it was when nothing came
    /// back before the connection failed, in this try or any before it, and otherwise the line that
    /// says the connection dropped, into its own session, so a call it made isn't made twice. Nil
    /// when neither can go: pictures it no longer has whole, or a session it can't pick back up.
    func retryText(for chat: Chat) -> String? {
        let items = conversation(for: chat).items
        let resumes = chat.sessionId != nil && agent(for: chat).capabilities.resume
        guard let index = items.lastIndex(where: { if case .user(_, _, _, false) = $0 { true } else { false } }),
              case .user(_, let text, let images, _) = items[index]
        else { return resumes ? Self.retryLine : nil }
        let cameBack = items[(index + 1)...].contains { item in
            switch item {
            case .text, .thinking, .tool, .ask: true
            default: false
            }
        }
        if !cameBack, images.isEmpty { return text }
        return resumes ? Self.retryLine : nil
    }

    /// The try is due: the turn goes again, with a message OriCode starts it with and never draws.
    private func tryAgain(_ chat: Chat) -> Bool {
        guard let text = retryText(for: chat), send(text, images: [], in: chat, internal: true) else { return false }
        Engine.logger.notice("thread \(chat.id.uuidString, privacy: .public) tries again after a failed connection")
        wentOn(chat, telling: false)
        return true
    }

    /// A thread waiting on a limit goes on before the reset it was told when the limit has started
    /// over already: a reset the account was granted was used, here (`used`) or in the agent's own
    /// app, which a reading shows as the window that stopped it running to a reset of its own.
    func goOnEarly(_ agent: String, used: Bool = false) {
        let waiting = (try? context.fetch(FetchDescriptor<Chat>(predicate: #Predicate { $0.resumeAt != nil }))) ?? []
        var due = false
        for chat in waiting where chat.providerID == agent && chat.retries == nil {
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

    /// A wait for a limit to reset, or for a try after a failed connection, is called off: on the
    /// limit card, by Continue in, by Stop, or when it's due for a thread that can't go on. An
    /// opener told the thread waits is told it stopped.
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

extension Chat {
    /// When the thread tries its turn again after the connection to its agent failed it, while it
    /// waits to (K-406).
    var retryAt: Date? {
        retries == nil ? nil : resumeAt
    }
}
