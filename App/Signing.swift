import Foundation

/// OriPass refusing to sign, which the engine reads out of the threads' own commands (K-409): one
/// notification naming every thread it blocks, a thread that meets it later added quietly, and one
/// more taking its place once signing works again. Nothing goes into a thread.
extension AppModel {
    func signingRefused(_ chat: Chat) {
        guard !signingBlocked.contains(chat.id) else { return }
        signingBlocked.append(chat.id)
        let verb = signingBlocked.count == 1 ? "is" : "are"
        notifier.signing(title: "OriPass refused to sign", body: "\(blockedNames) \(verb) waiting on it.", chatID: signingBlocked[0], quiet: signingBlocked.count > 1)
    }

    func signingWorks() {
        guard let first = signingBlocked.first else { return }
        notifier.signing(title: "OriPass signs again", body: "\(blockedNames) can go on.", chatID: first, quiet: false)
        signingBlocked = []
    }

    private var blockedNames: String {
        Self.named(signingBlocked.map { chat(withID: $0)?.title ?? "A thread" })
    }

    /// Titles as a sentence says them: up to three by name, past that two and a count.
    static func named(_ titles: [String]) -> String {
        guard titles.count > 1 else { return titles.first ?? "" }
        if titles.count > 3 { return "\(titles[0]), \(titles[1]) and \(titles.count - 2) more" }
        return titles.dropLast().joined(separator: ", ") + " and " + titles[titles.count - 1]
    }
}
