import Foundation

/// Named locks for what only one thread can use at a time, a simulator, an emulator's port, a
/// television (K-408). claim_lock takes one by any name, in one table for every project's threads;
/// a claim on a lock another thread holds waits its turn, first come first, and is answered the
/// moment the lock comes to it, or with who holds it once five minutes are up. A lock is its
/// thread's, whichever of its subagents claimed it, until release_lock gives it back or the thread
/// no longer works (works), is stopped, archived or deleted, or the engine goes; the claim that has
/// waited longest gets it then. They live in memory alone, since a quit or the engine going ends
/// every holder's work. Nothing polls: a waiting claim has one timer, called off when it's answered.
extension AppModel {
    /// How long a lock's name may be: a device or a port, not a brief.
    static let longestLockName = 200

    /// claim_lock: answered at once when the lock is free or already the thread's, and otherwise
    /// when it comes to the thread or the wait is up. A thread whose wait ran out keeps its place:
    /// its next claim goes into the line by when it first claimed. A thread may hold several, and
    /// two that each wait for the other's hear who holds it when the wait is up, which is what
    /// breaks the tie.
    func claimLock(_ named: String, from asking: UUID, within limit: Duration = .seconds(300)) async throws -> JSON {
        let name = try lockName(named)
        guard chat(withID: asking) != nil else { throw Refused(why: "The thread that asked is gone.") }
        let already = locks[name]?.holder == asking
        if locks[name] == nil {
            locks[name] = HeldLock(holder: asking)
        } else if !already {
            let key = UUID()
            let first = locks[name]?.places[asking] ?? .now
            locks[name]?.places[asking] = first
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let timer = Task {
                    guard (try? await Task.sleep(for: limit)) != nil, let index = self.locks[name]?.waiting.firstIndex(where: { $0.key == key }) else { return }
                    self.locks[name]?.waiting.remove(at: index).done.resume()
                }
                let claim = LockClaim(key: key, waiter: asking, first: first, done: done, timer: timer)
                let place = locks[name]?.waiting.firstIndex { $0.first > first } ?? locks[name]?.waiting.endIndex ?? 0
                locks[name]?.waiting.insert(claim, at: place)
            }
        }
        var answer: [String: JSON] = ["lock": .string(name)]
        guard let lock = locks[name] else {
            answer["yours"] = false
            answer["note"] = "Nobody holds it now. Call claim_lock again to take it."
            return .object(answer)
        }
        answer["yours"] = .bool(lock.holder == asking)
        answer["since"] = .string(lock.since.ISO8601Format())
        if lock.holder == asking {
            if already { answer["note"] = "This thread holds it already. Give it back with release_lock once you're done." }
            return .object(answer)
        }
        answer["holder"] = holder(of: lock)
        answer["note"] = .string("\(chat(withID: lock.holder)?.title ?? "Another thread") still holds it. Call claim_lock again to wait longer, or do something else and claim it later.")
        return .object(answer)
    }

    /// release_lock: the lock goes to the claim that has waited longest, or is free. One this
    /// thread doesn't hold is left as it is.
    func releaseLock(_ named: String, from asking: UUID) throws -> JSON {
        let name = try lockName(named)
        guard let lock = locks[name] else { throw Refused(why: "Nobody holds \(name), so there's nothing to release.") }
        guard lock.holder == asking else {
            throw Refused(why: "\(chat(withID: lock.holder)?.title ?? "Another thread") holds \(name), not this thread, so it stays theirs.")
        }
        pass(name)
        var answer: [String: JSON] = ["lock": .string(name), "released": true]
        if let next = locks[name] { answer["next"] = holder(of: next) }
        return .object(answer)
    }

    /// The thread was stopped, archived or deleted, or with `ifIdle` may no longer work: its claims
    /// still waiting are answered, its places in the lines are forgotten, and each lock it holds
    /// goes to the next claim.
    func letLocksGo(of id: UUID, ifIdle: Bool = false) {
        guard !locks.isEmpty, !ifIdle || chat(withID: id).map(works) != true else { return }
        for name in Array(locks.keys) {
            let theirs = locks[name]?.waiting.filter { $0.waiter == id } ?? []
            locks[name]?.waiting.removeAll { $0.waiter == id }
            locks[name]?.places[id] = nil
            for claim in theirs {
                claim.timer.cancel()
                claim.done.resume()
            }
            if locks[name]?.holder == id { pass(name) }
        }
    }

    /// The engine went, and every holder's work with it.
    func freeLocks() {
        let claims = locks.values.flatMap(\.waiting)
        locks = [:]
        for claim in claims {
            claim.timer.cancel()
            claim.done.resume()
        }
    }

    /// The lock goes to the claim first in line, with every other claim of that thread, whose
    /// place is forgotten then, or is free when none waits. A thread whose wait ran out and hasn't
    /// claimed again isn't waiting, so it's passed over and keeps its place for its next claim.
    private func pass(_ name: String) {
        guard let lock = locks[name] else { return }
        guard let next = lock.waiting.first?.waiter else {
            locks[name] = nil
            return
        }
        locks[name] = HeldLock(holder: next, waiting: lock.waiting.filter { $0.waiter != next }, places: lock.places.filter { $0.key != next })
        for claim in lock.waiting where claim.waiter == next {
            claim.timer.cancel()
            claim.done.resume()
        }
    }

    /// Any words, trimmed and compared as they are.
    private func lockName(_ named: String) throws -> String {
        let name = named.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Refused(why: "Name the lock in `lock`, the same words every thread that shares the thing uses.") }
        guard name.count <= Self.longestLockName else { throw Refused(why: "A lock's name is \(Self.longestLockName) characters at most.") }
        return name
    }

    /// Who holds a lock, for an agent in any project: the thread's name, its id and its project.
    private func holder(of lock: HeldLock) -> JSON {
        let chat = self.chat(withID: lock.holder)
        return ["thread": .string(chat?.title ?? Chat.untitled), "id": .string(lock.holder.uuidString), "project": .string(chat?.project?.name ?? "")]
    }
}

/// A lock and the thread holding it, since when, and the claims waiting for it in the order their
/// threads first claimed it. `places` keeps when each thread waiting, or whose wait ran out, first
/// claimed it, until the lock comes to it or it stops working.
struct HeldLock {
    let holder: UUID
    var since = Date.now
    var waiting: [LockClaim] = []
    var places: [UUID: Date] = [:]
}

/// A claim_lock call waiting for a held lock: what wakes it, and the timer that answers it once the
/// wait is up, called off when the lock comes to it first so it never wakes the Mac for nothing.
struct LockClaim {
    let key: UUID
    let waiter: UUID
    /// When its thread first claimed the lock, which is its place in the line.
    let first: Date
    let done: CheckedContinuation<Void, Never>
    let timer: Task<Void, Never>
}
