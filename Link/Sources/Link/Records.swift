import CloudKit
import CryptoKit
import Foundation

public enum Container {
    public static let identifier = "iCloud.com.realmeric.oricode"
}

/// The record types. A Mac's are sealed with its state key, a phone's with its pairing key. In the
/// clear there are only these names, record names and CloudKit's own dates.
public enum RecordType {
    public static let mac = "Mac"
    public static let project = "Project"
    public static let thread = "Thread"
    public static let ask = "Ask"
    public static let nudge = "Nudge"
    public static let phone = "Phone"
    public static let command = "Command"
    /// Not a record: the label a wrapped state key is sealed under.
    static let stateKey = "StateKey"
}

/// The fields, all in a record's encryptedValues.
public enum Field {
    /// The sealed content.
    public static let box = "box"
    /// A phone's public key and its proof that it read the code.
    public static let key = "key"
    public static let proof = "proof"
    /// The Mac's state key, sealed under the phone's pairing key.
    public static let wrapped = "wrapped"
    /// Which phone wrote a command, by its record's name, so the Mac knows whose key opens it.
    public static let phone = "phone"
    /// The Mac's answer to a command, sealed under that phone's key.
    public static let outcome = "outcome"
    /// A picture too big for its box: the same sealed bytes as a CKAsset, the one field outside
    /// encryptedValues, which can't hold an asset. Production's schema needs it deployed.
    public static let file = "file"
}

/// One zone per Mac in the private database, since database subscriptions don't fire for the
/// default zone.
public enum Zone {
    public static func id(mac: UUID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "mac-\(mac.uuidString)", ownerName: CKCurrentUserDefaultName)
    }

    public static func mac(of zone: CKRecordZone.ID) -> UUID? {
        guard zone.zoneName.hasPrefix("mac-") else { return nil }
        return UUID(uuidString: String(zone.zoneName.dropFirst(4)))
    }
}

/// Record names: a Mac's record is `mac`, the rest are their kind and the Mac's own id for them,
/// random UUIDs and request ids that mean nothing outside the Mac.
public enum RecordName {
    public static let mac = "mac"
    public static func project(_ id: UUID) -> String { "project-\(id.uuidString)" }
    public static func thread(_ id: UUID) -> String { "thread-\(id.uuidString)" }
    /// A page of a thread's conversation. It is a `Thread` record, the type Production's schema
    /// already has, so publishing a conversation asks for no schema deploy, which fails silently
    /// there; what opens a `Thread` record goes by this name, and an old phone's ThreadInfo doesn't
    /// decode from one.
    public static func talk(_ thread: UUID, page: Int) -> String { "\(talkPrefix)\(thread.uuidString)-\(page)" }
    private static let talkPrefix = "talk-"

    /// Whether a `Thread` record's name is a page of a conversation's, or one of its pictures.
    public static func isTalk(_ name: String) -> Bool {
        name.hasPrefix(talkPrefix)
    }

    /// One of a watched thread's pictures, its sealed bytes in its box or, too big for a box, in
    /// its file. Named as a page is, so an older phone takes it for a page that doesn't open.
    public static func picture(_ thread: UUID, _ id: String) -> String { "\(talkPrefix)\(thread.uuidString)\(pictureMark)\(id)" }
    private static let pictureMark = "-picture-"

    /// The thread and the picture a record's name holds, when it's a picture's.
    public static func picture(in name: String) -> (thread: UUID, id: String)? {
        guard name.hasPrefix(talkPrefix), let mark = name.range(of: pictureMark),
              let thread = UUID(uuidString: String(name[name.index(name.startIndex, offsetBy: talkPrefix.count)..<mark.lowerBound]))
        else { return nil }
        return (thread, String(name[mark.upperBound...]))
    }
    public static func ask(_ id: String) -> String { "ask-\(id)" }
    /// What OriPass leaves to the phone. An `Ask` record, as a page is a `Thread` one, and an old
    /// phone's AskInfo doesn't decode from it.
    public static func pass(_ id: String) -> String { "\(passPrefix)\(id)" }
    private static let passPrefix = "oripass-"

    public static func isPass(_ name: String) -> Bool {
        name.hasPrefix(passPrefix)
    }
    public static func nudge(_ id: String) -> String { "nudge-\(id)" }

    /// The id a name was made from: `thread-<id>` gives `<id>`.
    public static func id(in name: String) -> String {
        name.firstIndex(of: "-").map { String(name[name.index(after: $0)...]) } ?? name
    }
}

public enum MacState: String, Codable, Sendable {
    case awake, asleep, closed
}

public struct MacInfo: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var state: MacState

    public init(name: String, version: String, state: MacState) {
        self.name = name
        self.version = version
        self.state = state
    }
}

public struct ProjectInfo: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var initials: String
    /// Which of the Mac's eight badge colours, or nil for No folder, which has none.
    public var color: Int?
    /// Whether new threads start here when the phone names no project.
    public var starts: Bool
    /// Its place in the list, as the Mac orders projects.
    public var order: Int

    public init(id: UUID, name: String, initials: String, color: Int?, starts: Bool, order: Int) {
        self.id = id
        self.name = name
        self.initials = initials
        self.color = color
        self.starts = starts
        self.order = order
    }
}

/// A thread's state as the Mac's drawer and heads say it.
public enum ThreadStatus: String, Codable, Sendable {
    case working, asking, idle, stopped, failed
}

public struct ThreadInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var project: UUID
    public var title: String
    /// The agent it runs on, Claude Code's `claude` or another's id, for its mark's colour.
    public var agent: String
    public var status: ThreadStatus
    /// What it's on, as the Mac's heads say it: "Running swift test", "Writing".
    public var step: String?
    /// Lit rays, by where they stand, each with the agent that holds it.
    public var rays: [Int: String]
    /// Its latest finished reply, cut at 4,000 characters.
    public var reply: String?
    public var pinned: Bool
    public var updated: Date

    public init(id: UUID, project: UUID, title: String, agent: String, status: ThreadStatus, step: String?, rays: [Int: String], reply: String?, pinned: Bool, updated: Date) {
        self.id = id
        self.project = project
        self.title = title
        self.agent = agent
        self.status = status
        self.step = step
        self.rays = rays
        self.reply = reply
        self.pinned = pinned
        self.updated = updated
    }
}

/// One ask waiting on you, as the Mac's card shows it.
public struct AskInfo: Codable, Equatable, Sendable, Identifiable {
    public struct Choice: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var allows: Bool

        public init(id: String, name: String, allows: Bool) {
            self.id = id
            self.name = name
            self.allows = allows
        }
    }

    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        public var detail: String?

        public init(label: String, detail: String?) {
            self.label = label
            self.detail = detail
        }
    }

    public struct Question: Codable, Equatable, Sendable {
        public var text: String
        public var multiple: Bool
        public var options: [Option]

        public init(text: String, multiple: Bool, options: [Option]) {
            self.text = text
            self.multiple = multiple
            self.options = options
        }
    }

    /// The request id the Mac answers it by.
    public var id: String
    public var thread: UUID
    /// `permission` or `question`.
    public var kind: String
    /// "Run a command?", "Edit App/Store.swift?".
    public var title: String
    /// What it's on: a command, a path, a URL; nil when the title says it all.
    public var detail: String?
    /// Whether the detail is code, set in SF Mono.
    public var code: Bool
    /// The agent's own answers, when it gave them; Claude's asks have none.
    public var choices: [Choice]
    public var questions: [Question]
    /// The worker that asked, "Codex's worker · tests", when one did.
    public var worker: String?
    public var asked: Date

    public init(id: String, thread: UUID, kind: String, title: String, detail: String?, code: Bool, choices: [Choice], questions: [Question], worker: String?, asked: Date) {
        self.id = id
        self.thread = thread
        self.kind = kind
        self.title = title
        self.detail = detail
        self.code = code
        self.choices = choices
        self.questions = questions
        self.worker = worker
        self.asked = asked
    }

    public var isQuestion: Bool { kind == "question" }

    /// A permission's one line, for a notification's body.
    public var line: String {
        if isQuestion { return questions.first?.text ?? title }
        guard let detail else { return title }
        return detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? title
    }
}

/// What makes the phone buzz: the notification's words, made on the phone from this box. A box
/// from a Mac before P-23 has no project or agent, and decodes all the same.
public struct NudgeInfo: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A permission named no finer: a tool's, or any an older Mac wrote.
        case permission
        case run, edit, write, fetch, plan
        case question, reply, failed, stopped
        /// OriPass's, for no thread: its title is OriPass and its body the card's words.
        case pass

        /// It waits on an answer, so it may break through.
        public var asks: Bool {
            switch self {
            case .reply, .failed, .stopped: false
            default: true
            }
        }

        /// The fewest words for what it wants, under the thread's title.
        public var words: String {
            switch self {
            case .permission: "Needs your permission"
            case .run: "Run a command"
            case .edit: "Edit a file"
            case .write: "Write a file"
            case .fetch: "Fetch a page"
            case .plan: "Start a plan"
            case .question: "Asks you"
            case .reply: "Replied"
            case .failed: "Failed"
            case .stopped: "Stopped"
            case .pass: "Wants Face ID"
            }
        }
    }

    /// Where a notification's command stops being read, a long press in.
    public static let bodyLength = 1_000
    static let replyLength = 300
    static let replyLines = 3

    public var kind: Kind
    public var title: String
    public var body: String
    public var thread: UUID
    public var ask: String?
    /// A question's options, when it has one question of three or fewer, which go on its buttons.
    public var options: [String]
    /// The thread's project, for its name and the avatar's colour and letters.
    public var project: ProjectInfo?
    /// The agent it runs on, for the mark of a thread in no project.
    public var agent: String?
    /// OriPass's offer to renew a held pass, which puts Renew on the notification.
    public var renewal: PassRenewal?

    public init(kind: Kind, title: String, body: String, thread: UUID, ask: String?, options: [String], project: ProjectInfo? = nil, agent: String? = nil,
                renewal: PassRenewal? = nil) {
        self.kind = kind
        self.title = title
        self.body = body
        self.thread = thread
        self.ask = ask
        self.options = options
        self.project = project
        self.agent = agent
        self.renewal = renewal
    }

    /// The thread a pass's nudge names, which is none.
    public static let noThread = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Under the title: the project, which No folder isn't, and what it wants; for a pass, the
    /// card's first line.
    public var subtitle: String {
        if kind == .pass { return body.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "" }
        guard let name = project?.name, project?.color != nil else { return kind.words }
        return "\(name) · \(kind.words)"
    }

    /// The thread as this notification named it, for a tap that lands before its record has come.
    public var standIn: ThreadInfo {
        let status: ThreadStatus = switch kind {
        case .failed: .failed
        case .stopped: .stopped
        case .reply: .idle
        default: .asking
        }
        return ThreadInfo(id: thread, project: project?.id ?? UUID(), title: title, agent: agent ?? "", status: status, step: nil, rays: [:],
                          reply: body.isEmpty ? nil : body, pinned: false, updated: .now)
    }

    /// A reply's first lines as plain words, as many as a lock screen shows.
    public static func opening(of reply: String) -> String {
        let lines = reply.split(whereSeparator: \.isNewline).map(plain).filter { !$0.isEmpty }
        return String(lines.prefix(replyLines).joined(separator: "\n").prefix(replyLength))
    }

    private static func plain(_ line: Substring) -> String {
        let text = line.drop { $0 == "#" || $0 == " " }
        let parsed = try? AttributedString(markdown: String(text), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return parsed.map { String($0.characters) } ?? String(text)
    }

    /// Whether a turn's end buzzes, Settings › Phone's Never aside: a thread the phone wrote to
    /// always, since that's the end the phone waits for; a thread another thread opened never, or
    /// a lead's sub-threads would spam; any other when the phone should buzz at all.
    public static func endBuzzes(wrote: Bool, opened: Bool, nudging: @autoclosure () -> Bool) -> Bool {
        if wrote { return true }
        return !opened && nudging()
    }
}

public struct PhoneInfo: Codable, Equatable, Sendable {
    public var name: String

    public init(name: String) {
        self.name = name
    }
}

/// What the phone asks the Mac to do, each with a nonce the Mac remembers, so a saved copy sent
/// again is refused.
public struct Command: Codable, Equatable, Sendable {
    public enum Action: Codable, Equatable, Sendable {
        case answer(ask: String, thread: UUID, allow: Bool, choice: String?, answers: [String: String]?, message: String?)
        case stop(thread: UUID)
        case send(thread: UUID, text: String)
        case open(project: UUID?, text: String)
        /// This thread is on the phone's screen: said as it opens, which publishes its newest pages
        /// afresh, and every minute after. `from` asks for the pages from there on as well.
        case watch(thread: UUID, from: Int?, opening: Bool)
        /// Off the screen: the Mac stops publishing and takes the pages out of iCloud.
        case unwatch
        /// OriPass's request allowed with Face ID: the phone's signature over what OP-88 says is
        /// signed, which the Mac hands to OriPass as it is.
        case approve(request: String, signature: Data)
        /// Renew under Face ID (OP-91): the signature over what OP-91 says is signed, which stands
        /// a held pass again and answers the request.
        case renew(request: String, signature: Data)
        case deny(request: String)
        /// This phone's key for OriPass and its proof, for Settings › Phone's Register.
        case register(ask: String, name: String, publicKey: Data, proof: Data)
    }

    public var action: Action
    public var nonce: UUID

    public init(_ action: Action, nonce: UUID = UUID()) {
        self.action = action
        self.nonce = nonce
    }
}

/// The Mac's answer to a command: done, or refused and why, in one line, and for a new thread its id.
public struct Outcome: Codable, Equatable, Sendable {
    public var ok: Bool
    public var reason: String?
    public var thread: UUID?

    public init(ok: Bool, reason: String? = nil, thread: UUID? = nil) {
        self.ok = ok
        self.reason = reason
        self.thread = thread
    }

    public static func refused(_ reason: String) -> Outcome {
        Outcome(ok: false, reason: reason)
    }
}

extension CKRecord {
    /// Seals `value` into the record's box with `key`, under the record's own type and name.
    public func seal(_ value: some Encodable, key: SymmetricKey, field: String = Field.box) throws {
        let label = field == Field.box ? recordType : "\(recordType).\(field)"
        encryptedValues[field] = try Seal.seal(value, key: key, type: label, name: recordID.recordName)
    }

    public func open<Value: Decodable>(_ type: Value.Type, key: SymmetricKey, field: String = Field.box) throws -> Value {
        guard let box = encryptedValues[field] as? Data else { throw Seal.Refused() }
        let label = field == Field.box ? recordType : "\(recordType).\(field)"
        return try Seal.open(type, from: box, key: key, type: label, name: recordID.recordName)
    }

    /// A picture's bytes, sealed as they are rather than as JSON, which would grow them by a third:
    /// in the box when they fit, otherwise written to `spill` and sent as the record's file.
    public func seal(picture bytes: Data, key: SymmetricKey, spill: URL) throws {
        let sealed = try Seal.seal(bytes, key: key, type: recordType, name: recordID.recordName)
        if sealed.count <= TalkPicture.inline {
            encryptedValues[Field.box] = sealed
        } else {
            try sealed.write(to: spill)
            self[Field.file] = CKAsset(fileURL: spill)
        }
    }

    /// A picture's bytes, from its box or its file. The file CloudKit downloaded is deleted once
    /// read: it is sealed, but a picture stays off the phone's disk as far as the app can keep it.
    public func openPicture(key: SymmetricKey) -> Data? {
        var sealed = encryptedValues[Field.box] as? Data
        if sealed == nil, let file = (self[Field.file] as? CKAsset)?.fileURL {
            sealed = try? Data(contentsOf: file)
            try? FileManager.default.removeItem(at: file)
        }
        return sealed.flatMap { try? Seal.open($0, key: key, type: recordType, name: recordID.recordName) }
    }

    public func data(_ field: String) -> Data? {
        encryptedValues[field] as? Data
    }

    public func string(_ field: String) -> String? {
        encryptedValues[field] as? String
    }
}
