import Foundation

/// An ask of OriCode's own tools that the user answers after the call that asked has gone on
/// (K-404, engine/asking.ts): the first use of an app, a change that loosens what guards them. The
/// engine does what an Allow allowed and sends `ask.heard` with what the thread is told. A running
/// turn takes it at its next step, as a message never drawn; a thread at rest is sent it in a turn
/// OriCode starts and never draws, as a plan's owner is (PlanRun.swift), while the engine is
/// ready, the thread isn't archived and the ceiling has room. What can't go yet waits for the next
/// turn's end in any thread, and Stop on the thread drops it. Nothing polls.
extension AppModel {
    func heardLate(_ text: String, in chat: Chat) {
        lateAnswers[chat.id, default: []].append(text)
        tellLateAnswers()
    }

    /// Each thread with late answers waiting is sent them in one message, where it can be.
    func tellLateAnswers() {
        guard engineState == .ready else { return }
        for (id, told) in lateAnswers {
            guard let chat = chat(withID: id), chat.agentID == nil, !chat.archived else {
                lateAnswers[id] = nil
                continue
            }
            let conversation = conversation(for: chat)
            let text = told.joined(separator: "\n\n")
            guard !conversation.waitingAfterQuit, !heldInBlock(chat), whyTooLong(text, for: chat) == nil else { continue }
            if conversation.running || !conversation.waiting.isEmpty {
                guard agent(for: chat).capabilities.steer else { continue }
                sendIntoTurn(conversation.sentIntoTurn(text, images: [], unseen: true), in: chat)
            } else {
                guard conversations.values.count(where: \.running) + startingTasks.count < threadsAtOnce,
                      send(text, images: [], in: chat, internal: true)
                else { continue }
            }
            lateAnswers[id] = nil
        }
    }
}
