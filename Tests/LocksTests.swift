import Foundation
import SwiftData
import Testing
@testable import OriCode

/// Named locks threads take turns with (K-408): one table across every project, a claim on a held
/// lock answered the moment the lock comes to it, first come first, and every lock of a thread
/// given back when it no longer works, is stopped, archived or deleted, or the engine goes.
@MainActor
struct LocksTests {
    private let container: ModelContainer
    private let alpha: Project
    private let beta: Project

    init() throws {
        container = try TestStore.memory()
        alpha = Project(name: "alpha", path: "/tmp/alpha")
        beta = Project(name: "beta", path: "/tmp/beta")
        container.mainContext.insert(alpha)
        container.mainContext.insert(beta)
        try container.mainContext.save()
    }

    private func app() -> AppModel {
        let model = AppModel(container: container)
        model.support = FileManager.default.temporaryDirectory.appending(path: "oricode-locks-\(UUID().uuidString)", directoryHint: .isDirectory)
        model.providers = [.claude]
        model.engineState = .ready
        return model
    }

    /// A thread at work on a message of the user's.
    private func thread(_ title: String, in project: Project, model: AppModel) -> Chat {
        let chat = Chat(project: project, title: title, permissionMode: "acceptEdits")
        chat.provider = "claude"
        chat.started = true
        chat.titleIsCustom = true
        container.mainContext.insert(chat)
        model.conversation(for: chat).userSent("\(title).")
        return chat
    }

    private func done(_ chat: Chat) -> EngineEvent {
        EngineEvent(name: "turn.done", threadId: chat.id.uuidString, body: ["stopReason": "end_turn"])
    }

    private static let command: JSON = ["event": "heads", "heads": [["id": "b1", "kind": "command", "label": "xcrun simctl boot", "background": true]]]

    /// A claim the app waits on, once it's in the lock's line.
    private func claim(_ name: String, by chat: Chat, model: AppModel, behind: Int) async throws -> Task<JSON, Error> {
        let claim = Task { try await model.claimLock(name, from: chat.id) }
        try await until { model.locks[name]?.waiting.count == behind }
        return claim
    }

    /// Waits for what the app does in a Task, as long as a Mac under load needs.
    private func until(_ done: () throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while try !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func twoThreadsInTwoProjectsTakeTurnsWithALock() async throws {
        let model = app()
        let build = thread("Build", in: alpha, model: model)
        let tests = thread("Tests", in: beta, model: model)
        let first = try await model.claimLock("  ios-simulator ", from: build.id)
        #expect(first["lock"] == "ios-simulator" && first["yours"] == true && first["note"] == nil)
        // Claimed again by its holder, it says so at once.
        #expect(try await model.claimLock("ios-simulator", from: build.id)["note"] == "This thread holds it already. Give it back with release_lock once you're done.")
        let waiting = try await claim("ios-simulator", by: tests, model: model, behind: 1)
        let timer = try #require(model.locks["ios-simulator"]?.waiting.first?.timer)
        // Only its holder gives it back, and nothing changes when another tries.
        #expect(throws: AppModel.Refused.self) { try model.releaseLock("ios-simulator", from: tests.id) }
        #expect(throws: AppModel.Refused.self) { try model.releaseLock("tv", from: build.id) }
        #expect(model.locks["ios-simulator"]?.holder == build.id)
        let released = try model.releaseLock("ios-simulator", from: build.id)
        #expect(released["released"] == true && released["next"]?["id"]?.string == tests.id.uuidString && released["next"]?["project"] == "beta")
        let answer = try await waiting.value
        #expect(answer["yours"] == true && answer["holder"] == nil)
        #expect(model.locks["ios-simulator"]?.holder == tests.id && model.locks["ios-simulator"]?.waiting.isEmpty == true)
        // Its timer is called off with it, so nothing wakes when the five minutes are up.
        #expect(timer.isCancelled)
        _ = try model.releaseLock("ios-simulator", from: tests.id)
        #expect(model.locks.isEmpty)
    }

    @Test func aHeldLockGoesToItsClaimsInTheOrderTheyCame() async throws {
        let model = app()
        let first = thread("First", in: alpha, model: model)
        let second = thread("Second", in: beta, model: model)
        let third = thread("Third", in: alpha, model: model)
        _ = try await model.claimLock("emulator-5554", from: first.id)
        let secondClaim = try await claim("emulator-5554", by: second, model: model, behind: 1)
        let thirdClaim = try await claim("emulator-5554", by: third, model: model, behind: 2)
        #expect(try model.releaseLock("emulator-5554", from: first.id)["next"]?["thread"] == "Second")
        #expect(try await secondClaim.value["yours"] == true)
        #expect(model.locks["emulator-5554"]?.waiting.map(\.waiter) == [third.id])
        #expect(try model.releaseLock("emulator-5554", from: second.id)["next"]?["thread"] == "Third")
        #expect(try await thirdClaim.value["yours"] == true)
    }

    @Test func aThreadWhoseWaitRanOutKeepsItsPlaceInLine() async throws {
        let model = app()
        let first = thread("First", in: alpha, model: model)
        let second = thread("Second", in: beta, model: model)
        let third = thread("Third", in: alpha, model: model)
        _ = try await model.claimLock("ios-simulator", from: first.id)
        #expect(try await model.claimLock("ios-simulator", from: second.id, within: .milliseconds(50))["yours"] == false)
        let thirdClaim = try await claim("ios-simulator", by: third, model: model, behind: 1)
        let secondClaim = try await claim("ios-simulator", by: second, model: model, behind: 2)
        #expect(model.locks["ios-simulator"]?.waiting.map(\.waiter) == [second.id, third.id])
        #expect(try model.releaseLock("ios-simulator", from: first.id)["next"]?["thread"] == "Second")
        #expect(try await secondClaim.value["yours"] == true)
        // Its place is forgotten once the lock is its.
        #expect(model.locks["ios-simulator"]?.places.keys.sorted() == [third.id])
        #expect(try model.releaseLock("ios-simulator", from: second.id)["next"]?["thread"] == "Third")
        #expect(try await thirdClaim.value["yours"] == true)
        #expect(model.locks["ios-simulator"]?.places.isEmpty == true)
    }

    @Test func aClaimStillHeldAfterItsWaitSaysWhoHoldsItAndSinceWhen() async throws {
        let model = app()
        let tv = thread("TV", in: alpha, model: model)
        let other = thread("Other", in: beta, model: model)
        _ = try await model.claimLock("living-room-tv", from: tv.id)
        let answer = try await model.claimLock("living-room-tv", from: other.id, within: .milliseconds(50))
        #expect(answer["yours"] == false && answer["since"]?.string == model.locks["living-room-tv"]?.since.ISO8601Format())
        #expect(answer["holder"] == ["thread": "TV", "id": .string(tv.id.uuidString), "project": "alpha"])
        #expect(answer["note"] == "TV still holds it. Call claim_lock again to wait longer, or do something else and claim it later.")
        #expect(model.locks["living-room-tv"]?.waiting.isEmpty == true)
        // A name is any words up to the cap.
        await #expect(throws: AppModel.Refused.self) { try await model.claimLock("  ", from: tv.id) }
        await #expect(throws: AppModel.Refused.self) { try await model.claimLock(String(repeating: "x", count: 201), from: tv.id) }
    }

    @Test func aLockGoesWhenItsThreadNoLongerWorksNotWhenItsTurnEndsWithACommandLeftRunning() async throws {
        let model = app()
        let holder = thread("Holder", in: alpha, model: model)
        let next = thread("Next", in: beta, model: model)
        _ = try await model.claimLock("ios-simulator", from: holder.id)
        let waiting = try await claim("ios-simulator", by: next, model: model, behind: 1)
        model.route(EngineEvent(name: "heads", threadId: holder.id.uuidString, body: Self.command))
        model.route(done(holder))
        #expect(model.locks["ios-simulator"]?.holder == holder.id)
        model.route(EngineEvent(name: "heads", threadId: holder.id.uuidString, body: ["event": "heads", "heads": []]))
        #expect(try await waiting.value["yours"] == true)
        #expect(model.locks["ios-simulator"]?.holder == next.id)
    }

    @Test func stopArchiveAndDeleteEachGiveTheLockToTheNextClaim() async throws {
        let model = app()
        let stopped = thread("Stopped", in: alpha, model: model)
        let archived = thread("Archived", in: alpha, model: model)
        let deleted = thread("Deleted", in: beta, model: model)
        let last = thread("Last", in: beta, model: model)
        _ = try await model.claimLock("device", from: stopped.id)
        let toArchived = try await claim("device", by: archived, model: model, behind: 1)
        let toDeleted = try await claim("device", by: deleted, model: model, behind: 2)
        let toLast = try await claim("device", by: last, model: model, behind: 3)
        model.stop(in: stopped)
        #expect(try await toArchived.value["yours"] == true)
        // Archived with its turn over and a command it left running, so it still held the lock.
        model.route(EngineEvent(name: "heads", threadId: archived.id.uuidString, body: Self.command))
        model.route(done(archived))
        #expect(model.locks["device"]?.holder == archived.id)
        model.archive(archived)
        #expect(try await toDeleted.value["yours"] == true)
        model.delete(deleted)
        #expect(try await toLast.value["yours"] == true)
        #expect(model.locks["device"]?.holder == last.id && model.locks["device"]?.waiting.isEmpty == true)
    }

    @Test func aStoppedThreadsWaitingClaimLeavesTheLine() async throws {
        let model = app()
        let holder = thread("Holder", in: alpha, model: model)
        let gone = thread("Gone", in: alpha, model: model)
        let after = thread("After", in: beta, model: model)
        _ = try await model.claimLock("port-8080", from: holder.id)
        let goneClaim = try await claim("port-8080", by: gone, model: model, behind: 1)
        let afterClaim = try await claim("port-8080", by: after, model: model, behind: 2)
        model.stop(in: gone)
        #expect(try await goneClaim.value["yours"] == false)
        #expect(model.locks["port-8080"]?.waiting.map(\.waiter) == [after.id] && model.locks["port-8080"]?.places[gone.id] == nil)
        _ = try model.releaseLock("port-8080", from: holder.id)
        #expect(try await afterClaim.value["yours"] == true)
    }

    @Test func theEngineGoingFreesEveryLockAndAnswersEveryClaim() async throws {
        let model = app()
        let holder = thread("Holder", in: alpha, model: model)
        let other = thread("Other", in: beta, model: model)
        _ = try await model.claimLock("ios-simulator", from: holder.id)
        _ = try await model.claimLock("emulator-5554", from: other.id)
        let waiting = try await claim("ios-simulator", by: other, model: model, behind: 1)
        model.engineStopped()
        #expect(model.locks.isEmpty)
        #expect(try await waiting.value["yours"] == false)
    }
}
