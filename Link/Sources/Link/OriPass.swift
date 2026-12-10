import CryptoKit
import Foundation

/// OriPass's wire for an answer from the phone, as its cards OP-88 and OP-91 write it down, byte for
/// byte: what a request says and what the phone's key signs for it. OriCode carries a yes and can't
/// make one: the signature is the phone's, by a key OriPass registered with a finger, and OriPass
/// works the signed bytes out from its own copy of what it sent.
public enum PassWire {
    public static let version = 1
    /// A line longer than this closes the connection.
    public static let most = 16_384
    /// The longest name a phone may give itself.
    public static let longestName = 64
    private static let approving = "oripass.approve.v1"
    private static let renewing = "oripass.renew.v1"
    private static let registering = "oripass.register.v1"

    /// Four bytes of length, most significant first, and these bytes.
    public static func field(_ bytes: some Collection<UInt8>) -> Data {
        var count = UInt32(bytes.count).bigEndian
        return Data(bytes: &count, count: 4) + Data(bytes)
    }

    public static func field(_ words: String) -> Data { field(Data(words.utf8)) }

    /// The first eight bytes of the key's hash in capitals, a `-` after every four, as OriPass's
    /// card shows it beside the phone's name.
    public static func fingerprint(of publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { start in
            let from = hex.index(hex.startIndex, offsetBy: start)
            return String(hex[from..<hex.index(from, offsetBy: 4)])
        }.joined(separator: "-")
    }

    /// What a new key signs to show it's the phone's and not only a key.
    public static func registration(name: String, publicKey: Data) -> Data {
        Data(registering.utf8) + [0] + field(name) + field(publicKey)
    }

    static func approval(id: String, nonce: Data, wordsHash: Data) -> Data {
        Data(approving.utf8) + [0] + field(id) + field(nonce) + wordsHash
    }

    /// Renew's, under a tag of its own so neither answer's signature stands for the other's, and
    /// over the span and the hold's end, so what the phone showed is what OriPass does.
    static func renewal(id: String, nonce: Data, wordsHash: Data, renewFor: String, holdEnds: String) -> Data {
        Data(renewing.utf8) + [0] + field(id) + field(nonce) + wordsHash + field(renewFor) + field(holdEnds)
    }

    /// `yyyy-MM-ddTHH:mm:ssZ`, UTC.
    static func date(_ written: String) -> Date? {
        try? Date(written, strategy: .iso8601)
    }
}

/// One request of OriPass's, as it came down the socket. Every field is a string, `""` for one
/// with nothing to say, so every field is hashed; `act` stays the word OriPass sent, since the
/// hash is over that word.
public struct PassRequest: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// Thirty-two random bytes.
    public var nonce: Data
    /// `stranger`, `forwarded`, `signature` or `list`, and for a held pass `login` or `commit`.
    public var act: String
    /// What OriPass's card says, in lines, which the phone shows as it is.
    public var words: String
    public var app: String
    public var appID: String
    public var key: String
    public var keyFingerprint: String
    public var host: String
    public var hostKey: String
    /// At most ten minutes after OriPass's card rose (OP-91), where OP-88 said two.
    public var expires: String
    /// The span Renew stands a held pass again for, in whole hours as digits, and when the hold
    /// ends; both `""` for a pass that stands, which is offered no Renew. Not in `wordsHash`.
    public var renewFor: String
    public var holdEnds: String

    public init(id: String, nonce: Data, act: String, words: String, app: String, appID: String, key: String,
                keyFingerprint: String, host: String, hostKey: String, expires: String, renewFor: String = "", holdEnds: String = "") {
        self.id = id
        self.nonce = nonce
        self.act = act
        self.words = words
        self.app = app
        self.appID = appID
        self.key = key
        self.keyFingerprint = keyFingerprint
        self.host = host
        self.hostKey = hostKey
        self.expires = expires
        self.renewFor = renewFor
        self.holdEnds = holdEnds
    }

    /// A `request` line, read; nil for one missing a field. An OriPass before OP-91 sends neither
    /// of the renewal's strings, which reads as a pass that stands.
    public init?(line: [String: Any]) {
        func string(_ name: String) -> String? { line[name] as? String }
        guard let id = string("id"), let nonce = string("nonce").flatMap({ Data(base64Encoded: $0) }), nonce.count == 32,
              let act = string("act"), let words = string("words"), let app = string("app"), let appID = string("appID"),
              let key = string("key"), let keyFingerprint = string("keyFingerprint"), let host = string("host"),
              let hostKey = string("hostKey"), let expires = string("expires")
        else { return nil }
        self.init(id: id, nonce: nonce, act: act, words: words, app: app, appID: appID, key: key, keyFingerprint: keyFingerprint,
                  host: host, hostKey: hostKey, expires: expires, renewFor: string("renewFor") ?? "", holdEnds: string("holdEnds") ?? "")
    }

    private enum CodingKeys: String, CodingKey {
        case id, nonce, act, words, app, appID, key, keyFingerprint, host, hostKey, expires, renewFor, holdEnds
    }

    /// A box from a Mac before P-28 has no renewal, and reads as a pass that stands.
    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try box.decode(String.self, forKey: .id), nonce: try box.decode(Data.self, forKey: .nonce),
                  act: try box.decode(String.self, forKey: .act), words: try box.decode(String.self, forKey: .words),
                  app: try box.decode(String.self, forKey: .app), appID: try box.decode(String.self, forKey: .appID),
                  key: try box.decode(String.self, forKey: .key), keyFingerprint: try box.decode(String.self, forKey: .keyFingerprint),
                  host: try box.decode(String.self, forKey: .host), hostKey: try box.decode(String.self, forKey: .hostKey),
                  expires: try box.decode(String.self, forKey: .expires),
                  renewFor: try box.decodeIfPresent(String.self, forKey: .renewFor) ?? "",
                  holdEnds: try box.decodeIfPresent(String.self, forKey: .holdEnds) ?? "")
    }

    public var wordsHash: Data {
        let shown = [act, words, app, appID, key, keyFingerprint, host, hostKey, expires]
        return Data(SHA256.hash(data: shown.reduce(into: Data()) { $0.append(PassWire.field($1)) }))
    }

    /// What the phone's key signs for Allow Once: CryptoKit hashes it, so it's handed over whole.
    public var message: Data { PassWire.approval(id: id, nonce: nonce, wordsHash: wordsHash) }

    /// What it signs for Renew.
    public var renewMessage: Data {
        PassWire.renewal(id: id, nonce: nonce, wordsHash: wordsHash, renewFor: renewFor, holdEnds: holdEnds)
    }

    /// What Renew would do, for a held pass; nil for one that stands.
    public var renewal: PassRenewal? {
        renewFor.isEmpty ? nil : PassRenewal(hours: renewFor, holdEnds: holdEnds)
    }

    /// What a yes lets OriCode do, in the fewest words that are still true, for Face ID's line.
    /// An act a later OriPass adds reads as using a key.
    public var doing: String {
        switch act {
        case "stranger": host.isEmpty ? "connect to a server for the first time" : "connect to \(host) for the first time"
        case "login": host.isEmpty ? "log in to a server" : "log in to \(host)"
        case "commit": "sign a git commit"
        case "forwarded": "sign over a forwarded connection"
        case "list": "list its keys over a forwarded connection"
        case "signature": key.isEmpty ? "sign with an SSH key" : "sign with \(key)"
        default: "use an SSH key"
        }
    }

    /// Face ID's line for Allow Once: "Sign a git commit, once".
    public var allowReason: String {
        "\(doing.prefix(1).uppercased())\(doing.dropFirst()), once"
    }

    /// And for Renew: "Renew OriCode's pass for 8 hours and sign a git commit".
    public var renewReason: String {
        let pass = app.isEmpty ? "the pass" : "\(app)'s pass"
        guard let renewal else { return "Renew \(pass) and \(doing)" }
        return "Renew \(pass) for \(renewal.span) and \(doing)"
    }

    public var expiry: Date? { PassWire.date(expires) }

    /// Past `expires` the phone refuses by itself, and one that can't be read is past it.
    public func expired(now: Date = .now) -> Bool {
        guard let expiry else { return true }
        return now >= expiry
    }

    /// The card's first line, which says what it is: "OriCode wants to connect to buzul".
    public var statement: String {
        words.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? words
    }

    /// The lines after it, as they were sent.
    public var particulars: String {
        let lines = words.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return lines.count > 1 ? String(lines[1]) : ""
    }
}

/// What Renew stands a held pass again for (OP-91): a span of whole hours, never past the hold's end.
public struct PassRenewal: Codable, Equatable, Sendable {
    /// `renewFor`, as OriPass sent it.
    public var hours: String
    /// `holdEnds`, as OriPass sent it.
    public var holdEnds: String

    public init(hours: String, holdEnds: String) {
        self.hours = hours
        self.holdEnds = holdEnds
    }

    public var holdEnd: Date? { PassWire.date(holdEnds) }

    /// "8 hours", "1 hour".
    public var span: String {
        hours == "1" ? "1 hour" : "\(hours) hours"
    }

    /// "Renew for 8 hours, until 16 December at the latest", the hold's end on this phone's
    /// calendar: its time instead when it ends today.
    public func line(now: Date = .now, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String {
        guard let end = holdEnd else { return "Renew for \(span)" }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let until = calendar.isDate(end, inSameDayAs: now) ? end.formatted(style.hour().minute()) : end.formatted(style.day().month(.wide))
        return "Renew for \(span), until \(until) at the latest"
    }
}

/// How OriPass ended a request, its `closed` kept as it came, so an outcome or a reason a later
/// OriPass adds still reads, as ended.
public struct PassClosing: Codable, Equatable, Sendable {
    public var outcome: String
    public var reason: String?

    public init(outcome: String, reason: String? = nil) {
        self.outcome = outcome
        self.reason = reason
    }

    /// Refused: the answer reached OriPass and did nothing.
    public var failed: Bool { outcome == "refused" }

    /// What the phone says in the answer's place.
    public var words: String {
        switch outcome {
        case "approved": "Allowed once."
        case "renewed": "Renewed."
        case "denied": "Denied."
        case "answered-at-mac": "Answered at the Mac."
        case "expired": "Nobody answered in time."
        case "withdrawn": "OriPass locked, and took it back."
        case "gone": "The command that asked stopped waiting."
        case "refused":
            switch reason {
            case "bad-signature": "OriPass couldn't verify this iPhone's answer."
            case "expired": "Too late: it had ended."
            case "no-pass": "The pass had ended."
            case "replay": "It had been answered already."
            case "not-held": "The pass still stands, so there was nothing to renew."
            default: "OriPass refused it."
            }
        default: "Ended."
        }
    }
}

/// What OriPass leaves to the phone, in an `Ask` record named `oripass-<id>`: a request to answer,
/// or this phone's key to register. No thread holds it and no agent sees it: it isn't an ask of any
/// conversation, so only a command sealed by a paired phone reaches it.
public struct PassAsk: Codable, Equatable, Sendable, Identifiable {
    public enum Want: Codable, Equatable, Sendable {
        case approve(PassRequest)
        /// Settings › Phone's Register, which wants the phone's key and its proof.
        case register
    }

    public var id: String
    public var want: Want
    public var asked: Date
    /// How OriPass ended it, kept up a minute so the phone can say so.
    public var closed: PassClosing?

    public init(id: String, want: Want, asked: Date, closed: PassClosing? = nil) {
        self.id = id
        self.want = want
        self.asked = asked
        self.closed = closed
    }

    public var request: PassRequest? {
        if case .approve(let request) = want { request } else { nil }
    }
}
