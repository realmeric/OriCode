import Foundation
import SwiftData
import Testing
import UserNotifications
@testable import OriCode

/// OriPass refusing to sign (K-409): the engine's two events become one notification, grown by each
/// thread that meets the refusal and replaced by the one that says signing works again.
@MainActor
struct SigningTests {
    private let container: ModelContainer
    private let project: Project

    init() throws {
        container = try TestStore.memory()
        project = Project(name: "alpha", path: "/tmp/alpha")
        container.mainContext.insert(project)
        try container.mainContext.save()
    }

    private func thread(_ title: String) throws -> Chat {
        let chat = Chat(project: project, title: title, permissionMode: "acceptEdits")
        chat.started = true
        container.mainContext.insert(chat)
        try container.mainContext.save()
        return chat
    }

    @Test func oneNoticeGrowsWithEachThreadAndGivesWayToTheEnd() throws {
        let model = AppModel(container: container)
        var posted: [UNNotificationRequest] = []
        model.notifier.deliver = { posted.append($0) }
        let chats = try ["Build", "Tests", "Docs", "Release"].map(thread)
        let refused = { (chat: Chat) in model.route(EngineEvent(name: "signing.refused", threadId: chat.id.uuidString, body: ["event": "signing.refused"])) }

        refused(chats[0])
        refused(chats[0])
        refused(chats[1])
        refused(chats[0])
        refused(chats[2])
        refused(chats[3])
        model.route(EngineEvent(name: "signing.works", threadId: nil, body: ["event": "signing.works"]))
        model.route(EngineEvent(name: "signing.works", threadId: nil, body: ["event": "signing.works"]))

        #expect(posted.map(\.content.body) == [
            "Build is waiting on it.",
            "Build and Tests are waiting on it.",
            "Build, Tests and Docs are waiting on it.",
            "Build, Tests and 2 more are waiting on it.",
            "Build, Tests and 2 more can go on.",
        ])
        #expect(posted.map(\.content.title) == ["OriPass refused to sign", "OriPass refused to sign", "OriPass refused to sign", "OriPass refused to sign", "OriPass signs again"])
        #expect(Set(posted.map(\.identifier)) == [Notifier.signingID])
        #expect(posted.map(\.content.interruptionLevel) == [.active, .passive, .passive, .passive, .active])
        #expect(posted.allSatisfy { $0.content.userInfo["chat"] as? String == chats[0].id.uuidString })
    }

    @Test func aSwitchOfTheSocketForgetsItWithoutANotice() throws {
        let model = AppModel(container: container)
        var posted: [UNNotificationRequest] = []
        model.notifier.deliver = { posted.append($0) }
        let chat = try thread("Build")
        model.route(EngineEvent(name: "signing.refused", threadId: chat.id.uuidString, body: ["event": "signing.refused"]))
        model.tellSSHAgent()
        model.route(EngineEvent(name: "signing.works", threadId: nil, body: ["event": "signing.works"]))
        #expect(posted.map(\.content.title) == ["OriPass refused to sign"])
    }
}
