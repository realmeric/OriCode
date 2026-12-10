import CloudKit
import CryptoKit
import Foundation
import Observation
import os

/// The phone's side of the link: its pairing, the latest records its Mac wrote, opened with the
/// Mac's state key, and the commands it sends back. It reads on every push CloudKit sends, on the
/// Mac's word across the same Wi-Fi while it's in front, and whenever it's asked to; it polls only
/// off that Wi-Fi, in front, while a thread that works is on screen.
@MainActor
@Observable
public final class PhoneClient {
    public nonisolated static let logger = Logger(subsystem: "com.realmeric.oricode.phone", category: "client")
    public nonisolated static let differentAccount = "Sign in to the same Apple Account as your Mac."
    /// How long the Mac takes a command before refusing it, by CloudKit's clock.
    public nonisolated static let commandLife: TimeInterval = 600

    /// A command sent, until it has been answered and seen.
    public struct Sent: Identifiable, Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case waiting
            case done
            case refused(String)
        }

        public let id: String
        public let action: Command.Action
        public var state: State
        /// For a new thread, the thread the Mac made.
        public var thread: UUID?
        public let at: Date
        /// The last message of the conversation on screen when this one was sent.
        public var after: String?

        /// Refused by the Mac, or never taken in its time.
        public func undelivered(now: Date = .now) -> Bool {
            if case .refused = state { return true }
            return state == .waiting && now.timeIntervalSince(at) > PhoneClient.commandLife
        }
    }

    public private(set) var paired: Paired?
    public private(set) var pairing = false
    /// The one line when the phone and the Mac can't meet.
    public private(set) var problem: String?
    public private(set) var mac: MacInfo?
    public private(set) var projects: [UUID: ProjectInfo] = [:]
    public private(set) var threads: [UUID: ThreadInfo] = [:]
    public private(set) var asks: [String: AskInfo] = [:]
    /// What OriPass leaves to this phone, by its id. Memory only, like `talk`: a request lives ten
    /// minutes at most and is never written to the phone's disk.
    public private(set) var passes: [String: PassAsk] = [:]
    public private(set) var sent: [String: Sent] = [:]
    /// The conversation on screen. Memory only: it's in neither the cache nor any file.
    public private(set) var talk: ThreadTalk?
    /// The nudges the Mac wrote, by ask or reply; the notification extension shows them.
    public private(set) var nudges: [String: NudgeInfo] = [:]
    /// Threads a notification opened, as it named them, until their records come.
    public private(set) var named: [UUID: ThreadInfo] = [:]

    @ObservationIgnored var sync: ZoneSync?
    @ObservationIgnored var near: NearClient?
    @ObservationIgnored private var inFront = false
    /// The renewing of the lease, and the timed reads, while a thread is on screen.
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var watchedSince = ContinuousClock.now
    /// When the last page came, which its pictures follow within seconds.
    @ObservationIgnored private var pageAt = ContinuousClock.now
    /// Pictures asked for by name, once each while their thread is on screen.
    @ObservationIgnored private var picturesAsked: Set<String> = []
    /// The last watch command, which goes with the next: a Mac too old to know it never answers.
    @ObservationIgnored private var watchRecord: CKRecord.ID?
    /// Who answers for earlier pages when no Mac is behind the screen, in a screenshot.
    @ObservationIgnored public var earlierForScreenshots: ((Int) -> Void)?
    /// Every record of the Mac's zone as fetched, so a new state key can open them again.
    @ObservationIgnored var records: [CKRecord.ID: CKRecord] = [:]
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var fetchAgain = false
    /// Whether the Nudge subscription is saved: it can't be until the Mac has written a first
    /// Nudge, which makes the record type, so it's tried again after each read until it is.
    @ObservationIgnored private var nudgesAsked = false
    @ObservationIgnored let keychain: PhoneKeychain
    /// What this phone calls itself, to its Mac and to OriPass.
    @ObservationIgnored public let deviceName: String
    @ObservationIgnored let folder: URL
    @ObservationIgnored let registerForPushes: () -> Void

    var container: CKContainer { CKContainer(identifier: Container.identifier) }
    private var tokenFile: URL { folder.appending(path: "Token") }
    private var cacheFile: URL { folder.appending(path: "Cache.json") }

    /// What the phone last saw, kept so a launch shows it at once and reads behind it.
    public struct Cache: Codable, Sendable {
        public var mac: MacInfo?
        public var projects: [ProjectInfo]
        public var threads: [ThreadInfo]
        public var asks: [AskInfo]

        public init(mac: MacInfo?, projects: [ProjectInfo], threads: [ThreadInfo], asks: [AskInfo]) {
            self.mac = mac
            self.projects = projects
            self.threads = threads
            self.asks = asks
        }
    }

    public init(keychain: PhoneKeychain, deviceName: String, folder: URL, registerForPushes: @escaping () -> Void) {
        self.keychain = keychain
        self.deviceName = deviceName
        self.folder = folder
        self.registerForPushes = registerForPushes
        paired = keychain.read()
        if paired != nil {
            readCache()
            start()
        }
    }

    private func readCache() {
        guard let data = try? Data(contentsOf: cacheFile), let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return }
        show(cache)
    }

    private func writeCache() {
        let cache = Cache(mac: mac, projects: Array(projects.values), threads: Array(threads.values), asks: Array(asks.values))
        guard let data = try? JSONEncoder().encode(cache) else { return }
#if os(iOS)
        try? data.write(to: cacheFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
#else
        try? data.write(to: cacheFile, options: .atomic)
#endif
    }

    private func show(_ cache: Cache) {
        mac = cache.mac
        projects = Dictionary(cache.projects.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        threads = Dictionary(cache.threads.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        asks = Dictionary(cache.asks.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }

    /// A made-up Mac for screenshots of the screens, with nothing paired and nothing in CloudKit.
    public func showForScreenshots(_ cache: Cache) {
        paired = Paired(mac: UUID(), phone: "phone-screenshots", privateKey: Data(), pairingKey: Data(count: 32), stateKey: Data(count: 32))
        show(cache)
    }

    // MARK: Pairing

    /// The code read off the Mac's screen: the phone's record goes into the Mac's zone with its
    /// public key and the proof that it read the code, and the Mac writes the state key into it,
    /// wrapped for this phone alone.
    public func pair(with code: PairingCode) async {
        guard !pairing, paired == nil else { return }
        pairing = true
        problem = nil
        defer { pairing = false }
        guard (try? await container.accountStatus()) == .available else {
            Self.logger.notice("pairing: iCloud isn't available")
            problem = Self.differentAccount
            return
        }
        let own = Curve25519.KeyAgreement.PrivateKey()
        let name = "phone-\(UUID().uuidString)"
        let database = container.privateCloudDatabase
        do {
            let pairingKey = try Pairing.key(own: own, other: code.macKey, secret: code.secret, mac: code.mac, phone: name)
            let record = CKRecord(recordType: RecordType.phone, recordID: CKRecord.ID(recordName: name, zoneID: Zone.id(mac: code.mac)))
            record.encryptedValues[Field.key] = own.publicKey.rawRepresentation
            record.encryptedValues[Field.proof] = Pairing.proof(phoneKey: own.publicKey.rawRepresentation, secret: code.secret)
            try record.seal(PhoneInfo(name: deviceName), key: pairingKey)
            // A code read the moment it went up can beat the Mac's new zone to iCloud by a second.
            for attempt in 1...3 {
                do {
                    _ = try await database.save(record)
                    break
                } catch let error as CKError where (error.code == .zoneNotFound || error.code == .userDeletedZone) && attempt < 3 {
                    try await Task.sleep(for: .seconds(2))
                }
            }
            Self.logger.notice("pairing: the phone's record is saved")
            // The Mac looks every few seconds while its code is up.
            for _ in 0..<40 {
                try await Task.sleep(for: .seconds(1))
                let read = try await database.record(for: record.recordID)
                guard let wrapped = read.data(Field.wrapped) else { continue }
                let state = try Pairing.unwrap(wrapped, with: pairingKey, phone: name)
                let made = Paired(mac: code.mac, phone: name, privateKey: own.rawRepresentation, pairingKey: pairingKey.data, stateKey: state.data)
                keychain.write(made)
                paired = made
                Self.logger.notice("paired")
                start()
                return
            }
            _ = try? await database.deleteRecord(withID: record.recordID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            // The Mac's zone is in another account's database.
            problem = Self.differentAccount
        } catch {
            // A code used already, or one that ran out: its record was deleted by the Mac.
            Self.logger.notice("pairing failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// From the phone: its record goes, which tells the Mac, and so does everything it kept.
    public func unpair() {
        if let paired {
            let id = CKRecord.ID(recordName: paired.phone, zoneID: paired.zone)
            let database = container.privateCloudDatabase
            Task.detached { _ = try? await database.deleteRecord(withID: id) }
        }
        forget()
    }

    /// Unpaired, from either side: keys, records and the sync state go.
    public func forget() {
        keychain.remove()
        sync = nil
        near?.stop()
        near = nil
        records = [:]
        watching?.cancel()
        watching = nil
        watchRecord = nil
        talk = nil
        paired = nil
        mac = nil
        projects = [:]
        threads = [:]
        asks = [:]
        passes = [:]
        sent = [:]
        nudges = [:]
        named = [:]
        nudgesAsked = false
        try? FileManager.default.removeItem(at: tokenFile)
        try? FileManager.default.removeItem(at: cacheFile)
    }

    // MARK: Commands

    /// Sealed with this phone's pairing key, so the Mac knows which phone sent it and no other can
    /// write as it; the Mac answers into the same record.
    @discardableResult
    public func send(_ action: Command.Action) -> String? {
        guard let record = command(action) else { return nil }
        write(saving: [record])
        return record.recordID.recordName
    }

    /// The same, for a notification's button, which has the app only until the command is in
    /// iCloud: it returns once it is, or once it couldn't be.
    public func sendNow(_ action: Command.Action) async -> Bool {
        guard let record = command(action), let sync else { return false }
        do {
            let failed = try await sync.write(saving: [record], deleting: [])
            near?.tell()
            return failed.isEmpty
        } catch {
            return false
        }
    }

    private func command(_ action: Command.Action) -> CKRecord? {
        guard let record = sealed(action) else { return nil }
        let name = record.recordID.recordName
        sent[name] = Sent(id: name, action: action, state: .waiting, at: .now, after: talk?.lastMessage)
        return record
    }

    private func sealed(_ action: Command.Action) -> CKRecord? {
        guard let paired else { return nil }
        let record = CKRecord(recordType: RecordType.command, recordID: CKRecord.ID(recordName: "command-\(UUID().uuidString)", zoneID: paired.zone))
        record.encryptedValues[Field.phone] = paired.phone
        guard (try? record.seal(Command(action), key: paired.pairing)) != nil else { return nil }
        return record
    }

    /// The latest stop sent for a thread, while it matters.
    public func stopSent(for thread: UUID) -> Sent? {
        sent.values.filter { if case .stop(thread) = $0.action { true } else { false } }.max { $0.at < $1.at }
    }

    /// An undelivered command, sent again as a new one.
    public func resend(_ id: String) {
        guard let old = sent[id] else { return }
        clear(id)
        send(old.action)
    }

    /// Done with: its record goes.
    public func clear(_ id: String) {
        sent[id] = nil
        guard let paired else { return }
        write(deleting: [CKRecord.ID(recordName: id, zoneID: paired.zone)])
    }

    // MARK: Watching

    /// A thread came on screen: its lease starts, and its conversation comes in behind what's known.
    public func watch(_ thread: UUID) {
        if talk?.thread != thread {
            talk = ThreadTalk(thread: thread)
            picturesAsked = []
        }
        keepWatching(thread, from: nil, opening: true)
    }

    /// The thread left the screen, and what the phone held of it goes with it. By its id: pushing
    /// one thread over another can start the new screen ahead of ending the old.
    public func leave(_ thread: UUID) {
        guard talk?.thread == thread else { return }
        talk = nil
        picturesAsked = []
        stopWatching()
    }

    /// Scrolled to the top of what's in hand: the pages before it.
    public func earlier() {
        guard let talk, let from = talk.askEarlier() else { return }
        earlierForScreenshots?(from)
        say(.watch(thread: talk.thread, from: from, opening: false))
    }

    private func keepWatching(_ thread: UUID, from: Int?, opening: Bool) {
        say(.watch(thread: thread, from: from, opening: opening))
        watching?.cancel()
        watchedSince = .now
        watching = Task { [weak self] in
            var renewed = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now - renewed >= Leases.renewal {
                    renewed = .now
                    self.say(.watch(thread: thread, from: nil, opening: false))
                }
                if self.wantsReading { await self.fetch() }
            }
        }
    }

    private func stopWatching() {
        watching?.cancel()
        watching = nil
        say(.unwatch)
    }

    /// How long a first page is looked for: a Mac too old to publish one never answers.
    private static let firstPageWait: Duration = .seconds(30)

    /// A timed read: off the Mac's Wi-Fi, only while the thread on screen works or a page or an
    /// answer is on its way, and never while the Mac is away. Near it, the Mac's word says when.
    private var wantsReading: Bool {
        guard let talk, near?.connected != true, mac?.state ?? .awake == .awake else { return false }
        let status = threads[talk.thread]?.status
        let firstPage = talk.first == nil && ContinuousClock.now - watchedSince < Self.firstPageWait
        let pictures = ContinuousClock.now - pageAt < Self.firstPageWait && !talk.missing.isEmpty
        return status == .working || status == .asking || firstPage || pictures || talk.asked != nil
            || sent.values.contains { ThreadTalk.written($0, to: talk.thread) != nil && !$0.undelivered() }
    }

    /// What's on the screen, told to the Mac, in place of what was told before.
    private func say(_ action: Command.Action) {
        guard let record = sealed(action) else { return }
        let old = watchRecord
        watchRecord = record.recordID
        write(saving: [record], deleting: old.map { [$0] } ?? [])
    }

    /// A page in hand: messages sent from here that the Mac's transcript carries now stand once,
    /// in their real place.
    private func took(_ page: TalkPage) {
        guard let talk, talk.thread == page.thread else { return }
        talk.take(page)
        pageAt = .now
        let waiting = sent.values.filter { ThreadTalk.written($0, to: page.thread) != nil }.sorted { $0.at < $1.at }
        let outgoing = waiting.compactMap { message in
            ThreadTalk.written(message, to: page.thread).map { Talk.Outgoing(id: message.id, text: $0, after: message.after) }
        }
        for id in Talk.carried(outgoing, in: talk.lines) { sent[id] = nil }
    }

    /// The same pages, for a made-up Mac in a screenshot.
    public func showForScreenshots(_ page: TalkPage) {
        if talk?.thread != page.thread { talk = ThreadTalk(thread: page.thread) }
        took(page)
    }

    /// A picture's bytes, for a made-up Mac in a screenshot.
    public func showForScreenshots(picture id: String, _ data: Data) {
        talk?.take(picture: id, data)
    }

    /// OriPass's asks, for a made-up Mac in a screenshot.
    public func showForScreenshots(_ shown: [PassAsk]) {
        passes = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }

    /// The made-up Mac took a command: a pass answered ends as OriPass's `closed` would say, and a
    /// registration leaves.
    public func settleForScreenshots(_ id: String) {
        sent[id]?.state = .done
        switch sent[id]?.action {
        case .approve(let request, _): passes[request]?.closed = PassClosing(outcome: "approved")
        case .renew(let request, _): passes[request]?.closed = PassClosing(outcome: "renewed")
        case .deny(let request): passes[request]?.closed = PassClosing(outcome: "denied")
        case .register(let ask, _, _, _): passes[ask] = nil
        default: break
        }
    }

    /// OriPass on the made-up Mac closed a request by itself, as a caller hanging up does.
    public func closeForScreenshots(_ pass: String, _ closing: PassClosing) {
        passes[pass]?.closed = closing
    }

    /// A message the made-up Mac refused.
    public func refuseForScreenshots(_ id: String) {
        sent[id]?.state = .refused("")
    }

    // MARK: The zone

    func start() {
        guard sync == nil, let paired else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sync = ZoneSync(zone: paired.zone, token: try? Data(contentsOf: tokenFile))
        self.sync = sync
        near = NearClient(paired: paired) { [weak self] in
            Task { await self?.fetch() }
        }
        if inFront { near?.start() }
        registerForPushes()
        Task {
            try? await sync.subscribe()
            await fetch()
        }
    }

    private func askForNudges() {
        guard !nudgesAsked, let sync else { return }
        nudgesAsked = true
        Task {
            do {
                try await sync.subscribeToNudges()
                Self.logger.notice("subscribed to nudges")
            } catch {
                Self.logger.notice("couldn't subscribe to nudges yet: \(error.localizedDescription, privacy: .public)")
                nudgesAsked = false
            }
        }
    }

    /// What the Mac wrote since the last read; one at a time, and asked again meanwhile it reads
    /// again after. A zone that's gone is the Mac having turned the phone off.
    public func fetch() async {
        guard let sync else { return }
        guard !fetching else { return fetchAgain = true }
        fetching = true
        defer { fetching = false }
        repeat {
            fetchAgain = false
            do {
                let changes = try await sync.fetch()
                guard sync === self.sync else { return }
                // Pages first, so a picture read with its page is one the rows want.
                let pictures = changes.changed.filter { RecordName.picture(in: $0.recordID.recordName) != nil }
                for record in changes.changed where RecordName.picture(in: record.recordID.recordName) == nil { fetched(record) }
                for record in pictures { openPicture(record) }
                for (id, type) in changes.deleted { gone(id, type: type) }
                try? sync.tokenData?.write(to: tokenFile, options: .atomic)
                let talks = changes.changed.allSatisfy { RecordName.isTalk($0.recordID.recordName) }
                if !talks || !changes.deleted.isEmpty { writeCache() }
                askForNudges()
                await askForPictures()
            } catch ZoneSync.Gone.zone {
                Self.logger.notice("the Mac's zone is gone")
                forget()
                return
            } catch {
                Self.logger.error("couldn't read: \(error.localizedDescription, privacy: .public)")
            }
        } while fetchAgain
    }

    /// The pictures the rows show that no read brought, asked for by name: those written before
    /// this phone's last read, which a screen opened afresh names again.
    private func askForPictures() async {
        guard let talk, let sync, let paired else { return }
        let ids = talk.missing.subtracting(picturesAsked)
        guard !ids.isEmpty else { return }
        picturesAsked.formUnion(ids)
        let names = ids.map { CKRecord.ID(recordName: RecordName.picture(talk.thread, $0), zoneID: paired.zone) }
        for record in (try? await sync.records(names)) ?? [] { openPicture(record) }
    }

    /// A picture of the thread on screen, into memory with its rows; any other's is let go.
    private func openPicture(_ record: CKRecord) {
        guard let (thread, id) = RecordName.picture(in: record.recordID.recordName), let talk, talk.thread == thread,
              let key = paired?.state, let bytes = record.openPicture(key: key)
        else {
            if let file = (record[Field.file] as? CKAsset)?.fileURL { try? FileManager.default.removeItem(at: file) }
            return
        }
        talk.take(picture: id, bytes)
    }

    /// A thread by what's known of it: its record, or what a notification said.
    public func thread(_ id: UUID) -> ThreadInfo? {
        threads[id] ?? named[id]
    }

    /// A notification's tap: its thread is on screen at once from what the notification said, and
    /// filled in from iCloud, the record itself if a read since the last token doesn't bring it.
    public func land(on nudge: NudgeInfo) async {
        let id = nudge.thread
        if threads[id] == nil { named[id] = nudge.standIn }
        if let project = nudge.project, projects[project.id] == nil { projects[project.id] = project }
        await fetch()
        guard threads[id] == nil, let sync, let paired,
              let record = try? await sync.record(CKRecord.ID(recordName: RecordName.thread(id), zoneID: paired.zone))
        else { return }
        fetched(record)
    }

    /// The Nudge a push names, for a tap on a notification the extension couldn't open in time.
    public func nudge(in userInfo: sending [AnyHashable: Any]) async -> NudgeInfo? {
        guard let paired, let sync, let id = ZoneSync.nudge(in: userInfo, for: paired.zone) else { return nil }
        return try? await sync.record(id).open(NudgeInfo.self, key: paired.state)
    }

    /// In front, the phone stays connected to its Mac on the same Wi-Fi; behind, it lets go.
    public func inFront(_ front: Bool) {
        guard front != inFront else { return }
        inFront = front
        if front { near?.start() } else { near?.stop() }
        // Behind, what's on screen stays and the lease lapses by itself: Control Center pulled
        // down isn't leaving. In front again it goes on from the page last held, which leaves no
        // gap however far the thread went on.
        guard let talk else { return }
        if front {
            keepWatching(talk.thread, from: talk.last, opening: false)
        } else {
            watching?.cancel()
            watching = nil
        }
    }

    /// A push from the Mac's zone.
    public func pushed(_ userInfo: [AnyHashable: Any]) async {
        guard let zone = paired?.zone, ZoneSync.isPush(userInfo, for: zone) else { return }
        await fetch()
    }

    private func write(saving: [CKRecord] = [], deleting: [CKRecord.ID] = []) {
        guard let sync else { return }
        Task {
            do {
                let failed = try await sync.write(saving: saving, deleting: deleting)
                near?.tell()
                for (id, error) in failed {
                    Self.logger.error("couldn't write \(id.recordName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    if sent[id.recordName] != nil { sent[id.recordName]?.state = .refused(error.localizedDescription) }
                }
            } catch {
                Self.logger.error("couldn't write: \(error.localizedDescription, privacy: .public)")
                for record in saving where sent[record.recordID.recordName] != nil {
                    sent[record.recordID.recordName]?.state = .refused(error.localizedDescription)
                }
            }
        }
    }

    private func fetched(_ record: CKRecord) {
        // A page is opened and held in `talk`, and the Mac seals its pages again with a new key.
        if RecordName.isTalk(record.recordID.recordName) { return open(record) }
        records[record.recordID] = record
        guard var paired else { return }
        switch record.recordType {
        case RecordType.phone:
            // The Mac's new state key, after another phone left: everything is opened again with it.
            guard record.recordID.recordName == paired.phone, let wrapped = record.data(Field.wrapped),
                  let state = try? Pairing.unwrap(wrapped, with: paired.pairing, phone: paired.phone), state.data != paired.stateKey
            else { return }
            paired.stateKey = state.data
            keychain.write(paired)
            self.paired = paired
            for record in records.values { open(record) }
        case RecordType.command:
            let name = record.recordID.recordName
            guard record.string(Field.phone) == paired.phone, let outcome = try? record.open(Outcome.self, key: paired.pairing, field: Field.outcome) else { return }
            if sent[name] != nil {
                sent[name]?.state = outcome.ok ? .done : .refused(outcome.reason ?? "")
                sent[name]?.thread = outcome.thread
            }
            // Read: the record has done its work. What it said stays in `sent` until cleared.
            records[record.recordID] = nil
            write(deleting: [record.recordID])
        default:
            open(record)
        }
    }

    /// One of the Mac's records, opened; one sealed with a key this phone no longer has is skipped
    /// until the Mac seals it again.
    private func open(_ record: CKRecord) {
        guard let key = paired?.state else { return }
        switch record.recordType {
        case RecordType.mac:
            if let info = try? record.open(MacInfo.self, key: key) { mac = info }
        case RecordType.project:
            if let info = try? record.open(ProjectInfo.self, key: key) { projects[info.id] = info }
        case RecordType.thread where RecordName.isTalk(record.recordID.recordName):
            if let page = try? record.open(TalkPage.self, key: key) { took(page) }
        case RecordType.thread:
            if let info = try? record.open(ThreadInfo.self, key: key) { threads[info.id] = info }
        case RecordType.ask where RecordName.isPass(record.recordID.recordName):
            if let info = try? record.open(PassAsk.self, key: key) { passes[info.id] = info }
        case RecordType.ask:
            if let info = try? record.open(AskInfo.self, key: key) { asks[info.id] = info }
        case RecordType.nudge:
            if let info = try? record.open(NudgeInfo.self, key: key) { nudges[RecordName.id(in: record.recordID.recordName)] = info }
        default:
            break
        }
    }

    private func gone(_ id: CKRecord.ID, type: String) {
        records[id] = nil
        let named = RecordName.id(in: id.recordName)
        switch type {
        case RecordType.phone where id.recordName == paired?.phone:
            Self.logger.notice("the Mac unpaired this phone")
            forget()
        case RecordType.project:
            if let project = UUID(uuidString: named) { projects[project] = nil }
        // A page taken out of iCloud isn't this: `named` is no UUID, and what's on screen stays
        // readable with the Mac asleep or closed.
        case RecordType.thread:
            if let thread = UUID(uuidString: named) { threads[thread] = nil }
        case RecordType.ask where RecordName.isPass(id.recordName):
            passes[named] = nil
        case RecordType.ask:
            asks[named] = nil
        case RecordType.nudge:
            nudges[named] = nil
        default:
            break
        }
    }
}
