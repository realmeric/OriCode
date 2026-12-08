import AppKit
import UserNotifications

/// One notification when a thread finishes or waits on you while you're elsewhere, one while
/// OriPass refuses to sign, and the Dock badge counting the asks that wait. Clicking a notification
/// opens its thread, or for an ask the queue of everything waiting, on that ask.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var open: ((UUID) -> Void)?
    /// An ask's notification: the thread it waits in and the ask, which its click opens the queue on.
    var openAsk: ((UUID, String) -> Void)?
    private var asked = false
    /// The count the Dock shows, which is set again only when it changes.
    private var badged = 0

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    /// Where a request goes instead of the system's center, for a test to read what was posted
    /// whatever Settings' switch says on the Mac it runs on.
    var deliver: ((UNNotificationRequest) -> Void)?

    func post(title: String, body: String, chatID: UUID, ask: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["chat": chatID.uuidString, "ask": ask ?? ""]
        content.threadIdentifier = chatID.uuidString
        // One per thread: a newer one replaces what that thread said before.
        add(UNNotificationRequest(identifier: chatID.uuidString, content: content, trigger: nil))
    }

    nonisolated static let signingID = "signing"

    /// The one notification of OriPass refusing to sign, about every thread it blocks (K-409), so
    /// it shows with OriCode in front too. Each post takes the last one's place: a `quiet` one adds
    /// a thread to it with no banner, and a click opens `chatID`, the first thread it blocked.
    func signing(title: String, body: String, chatID: UUID, quiet: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["chat": chatID.uuidString, "ask": ""]
        content.interruptionLevel = quiet ? .passive : .active
        add(UNNotificationRequest(identifier: Self.signingID, content: content, trigger: nil))
    }

    private func add(_ request: UNNotificationRequest) {
        if let deliver { return deliver(request) }
        guard UserDefaults.standard.object(forKey: "notify") as? Bool ?? true else { return }
        let center = UNUserNotificationCenter.current()
        let first = !asked
        asked = true
        Task {
            if first { _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge]) }
            try? await center.add(request)
        }
    }

    func clear(chatID: UUID) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [chatID.uuidString])
    }

    func badge(_ waiting: Int) {
        guard waiting != badged else { return }
        badged = waiting
        NSApp.dockTile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
    }

    /// With OriCode in front only the signing notice shows, and a quiet one goes to the list alone.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard notification.request.identifier == Self.signingID else { return [] }
        return notification.request.content.interruptionLevel == .passive ? [.list] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let chat = info["chat"] as? String
        let ask = info["ask"] as? String
        await MainActor.run { clicked(chat: chat, ask: ask) }
    }

    func clicked(chat: String?, ask: String?) {
        guard let id = chat.flatMap(UUID.init) else { return }
        NSApp.activate()
        if let ask, !ask.isEmpty, let openAsk {
            openAsk(id, ask)
        } else {
            open?(id)
        }
    }
}
