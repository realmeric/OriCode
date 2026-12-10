import CryptoKit
import Foundation
import Testing
@testable import Link

/// OriPass's bytes, held to its cards OP-88 and OP-91 and to the vectors its own tests hold.
struct OriPassTests {
    /// The request on OP-88's card.
    nonisolated(unsafe) static let line: [String: Any] = [
        "v": 1, "type": "request", "id": "6f1d2c3a-0b7e-4f10-9a55-3e1c7a2b9d04", "nonce": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=",
        "act": "stranger",
        "words": "OriCode wants to use an SSH key\nKey: Sunucu anahtarı\nGoing to: buzul\nHost key: SHA256:DemoDemoDemoDemoDemoDemoDemoDemoDemoDemoDem\nAsked by: ssh › zsh › claude › OriCode",
        "app": "OriCode", "appID": "com.realmeric.oricode", "key": "Sunucu anahtarı", "keyFingerprint": "SHA256:KeyDemoKeyDemoKeyDemoKeyDemoKeyDemoKeyDemoK",
        "host": "buzul", "hostKey": "SHA256:DemoDemoDemoDemoDemoDemoDemoDemoDemoDemoDem", "expires": "2026-11-02T21:03:00Z",
    ]

    /// The request on OP-91's card, for a held pass.
    nonisolated(unsafe) static let held: [String: Any] = [
        "v": 1, "type": "request", "id": "0c3e9f1a-7d42-4b8e-a1f6-52d9e0b7c813", "nonce": "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=",
        "act": "commit",
        "words": "OriCode wants to sign a git commit\nKey: Sunucu anahtarı\nAsked by: ssh-keygen › git › zsh › claude › OriCode\nIts pass ended at 03:00 and is held until 16 December, 19:00",
        "app": "OriCode", "appID": "com.realmeric.oricode", "key": "Sunucu anahtarı", "keyFingerprint": "SHA256:KeyDemoKeyDemoKeyDemoKeyDemoKeyDemoKeyDemoK",
        "host": "", "hostKey": "", "expires": "2026-12-10T00:14:00Z", "renewFor": "8", "holdEnds": "2026-12-16T16:00:00Z",
    ]

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @Test func theMessageIsTheCardsTo() throws {
        let request = try #require(PassRequest(line: Self.line))
        #expect(request.nonce == Data(0..<32))
        #expect(hex(request.wordsHash) == "e50a7383763f73c21489aa4985b93bc6abacc8bd28e6f3f5240b04eb92c920c8")
        #expect(request.message.count == 127)
        #expect(hex(request.message) == "6f7269706173732e617070726f76652e7631000000002436663164326333612d30623765"
            + "2d346631302d396135352d3365316337613262396430340000002000010203040506"
            + "0708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1fe50a7383763f73c21489"
            + "aa4985b93bc6abacc8bd28e6f3f5240b04eb92c920c8")
    }

    @Test func theRenewMessageIsOP91s() throws {
        let request = try #require(PassRequest(line: Self.held))
        #expect(request.nonce == Data(32..<64))
        #expect(hex(request.wordsHash) == "400216cfa8f6dad08aaaaa0ec554851b0f948dde091d5df5a2da716757a21071")
        #expect(request.renewMessage.count == 154)
        #expect(hex(request.renewMessage) == "6f7269706173732e72656e65772e7631000000002430633365396631612d376434322d"
            + "346238652d613166362d35326439653062376338313300000020202122232425262728"
            + "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f400216cfa8f6dad08aaaaa0e"
            + "c554851b0f948dde091d5df5a2da716757a21071000000013800000014323032362d31"
            + "322d31365431363a30303a30305a")
        // Allow Once on the same request is OP-88's message, unchanged.
        #expect(request.message.prefix(19) == Data("oripass.approve.v1".utf8) + [0])
        #expect(request.message.suffix(32) == request.wordsHash)
    }

    @Test func neitherAnswersSignatureStandsForTheOthers() throws {
        let request = try #require(PassRequest(line: Self.held))
        let phone = P256.Signing.PrivateKey()
        let allow = try phone.signature(for: request.message)
        let renew = try phone.signature(for: request.renewMessage)
        #expect(phone.publicKey.isValidSignature(allow, for: request.message))
        #expect(phone.publicKey.isValidSignature(renew, for: request.renewMessage))
        #expect(!phone.publicKey.isValidSignature(allow, for: request.renewMessage))
        #expect(!phone.publicKey.isValidSignature(renew, for: request.message))
        // A renewal is over its span and its hold's end: another of either doesn't verify.
        var longer = request
        longer.renewFor = "24"
        #expect(longer.wordsHash == request.wordsHash)
        #expect(!phone.publicKey.isValidSignature(renew, for: longer.renewMessage))
        var later = request
        later.holdEnds = "2026-12-17T16:00:00Z"
        #expect(!phone.publicKey.isValidSignature(renew, for: later.renewMessage))
    }

    @Test func aStandingPassIsOfferedNoRenew() throws {
        let standing = try #require(PassRequest(line: Self.line))
        #expect(standing.renewFor.isEmpty && standing.holdEnds.isEmpty)
        #expect(standing.renewal == nil)
        var empty = Self.held
        empty["renewFor"] = ""
        empty["holdEnds"] = ""
        #expect(try #require(PassRequest(line: empty)).renewal == nil)
        #expect(try #require(PassRequest(line: Self.held)).renewal == PassRenewal(hours: "8", holdEnds: "2026-12-16T16:00:00Z"))
    }

    /// A box sealed by a Mac before P-28 has neither string, and opens as a pass that stands.
    @Test func anOlderMacsBoxOpensAsAPassThatStands() throws {
        let request = try #require(PassRequest(line: Self.held))
        var written = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(written["renewFor"] as? String == "8")
        written["renewFor"] = nil
        written["holdEnds"] = nil
        let older = try JSONDecoder().decode(PassRequest.self, from: JSONSerialization.data(withJSONObject: written))
        #expect(older.renewal == nil)
        #expect(older.message == request.message)
        let back = try JSONDecoder().decode(PassRequest.self, from: JSONEncoder().encode(request))
        #expect(back == request)
    }

    @Test func renewSaysForHowLongAndUntilWhen() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Istanbul"))
        let locale = Locale(identifier: "en_GB")
        let renewal = try #require(PassRequest(line: Self.held)?.renewal)
        let asked = try #require(PassWire.date("2026-12-10T00:04:00Z"))
        #expect(renewal.line(now: asked, calendar: calendar, locale: locale) == "Renew for 8 hours, until 16 December at the latest")
        // The hold's last day: its hour, on this phone's clock.
        let lastDay = try #require(PassWire.date("2026-12-16T09:00:00Z"))
        #expect(renewal.line(now: lastDay, calendar: calendar, locale: locale) == "Renew for 8 hours, until 19:00 at the latest")
        #expect(PassRenewal(hours: "1", holdEnds: renewal.holdEnds).line(now: asked, calendar: calendar, locale: locale)
            == "Renew for 1 hour, until 16 December at the latest")
        #expect(PassRenewal(hours: "4", holdEnds: "soon").line(now: asked, calendar: calendar, locale: locale) == "Renew for 4 hours")
    }

    @Test func eachActHasWordsForFaceID() throws {
        let held = try #require(PassRequest(line: Self.held))
        #expect(held.allowReason == "Sign a git commit, once")
        #expect(held.renewReason == "Renew OriCode's pass for 8 hours and sign a git commit")
        var request = try #require(PassRequest(line: Self.line))
        #expect(request.allowReason == "Connect to buzul for the first time, once")
        let words = ["login": "log in to buzul", "forwarded": "sign over a forwarded connection", "signature": "sign with Sunucu anahtarı",
                     "list": "list its keys over a forwarded connection", "commit": "sign a git commit", "teleport": "use an SSH key"]
        for (act, doing) in words {
            request.act = act
            #expect(request.doing == doing)
        }
    }

    @Test func everyEndHasWordsAndAnUnknownOneReadsAsEnded() throws {
        let words: [(PassClosing, String)] = [
            (PassClosing(outcome: "approved"), "Allowed once."),
            (PassClosing(outcome: "renewed"), "Renewed."),
            (PassClosing(outcome: "denied"), "Denied."),
            (PassClosing(outcome: "answered-at-mac"), "Answered at the Mac."),
            (PassClosing(outcome: "expired"), "Nobody answered in time."),
            (PassClosing(outcome: "withdrawn"), "OriPass locked, and took it back."),
            (PassClosing(outcome: "gone"), "The command that asked stopped waiting."),
            (PassClosing(outcome: "refused", reason: "bad-signature"), "OriPass couldn't verify this iPhone's answer."),
            (PassClosing(outcome: "refused", reason: "expired"), "Too late: it had ended."),
            (PassClosing(outcome: "refused", reason: "no-pass"), "The pass had ended."),
            (PassClosing(outcome: "refused", reason: "replay"), "It had been answered already."),
            (PassClosing(outcome: "refused", reason: "not-held"), "The pass still stands, so there was nothing to renew."),
            (PassClosing(outcome: "refused", reason: "moon"), "OriPass refused it."),
            (PassClosing(outcome: "vanished"), "Ended."),
        ]
        for (closing, said) in words {
            #expect(closing.words == said)
            #expect(closing.failed == (closing.outcome == "refused"))
        }
        // Sealed with an outcome this phone has never heard of, it opens all the same.
        let request = try #require(PassRequest(line: Self.held))
        let ask = PassAsk(id: request.id, want: .approve(request), asked: .now, closed: PassClosing(outcome: "vanished", reason: "later"))
        let key = SymmetricKey(size: .bits256)
        let box = try Seal.seal(ask, key: key, type: "Ask", name: RecordName.pass(request.id))
        let back = try Seal.open(PassAsk.self, from: box, key: key, type: "Ask", name: RecordName.pass(request.id))
        #expect(back.closed?.words == "Ended.")
        #expect(back.request?.renewMessage == request.renewMessage)
    }

    @Test func aRenewalRidesItsNudgeAndAnOlderNudgeHasNone() throws {
        let renewal = PassRenewal(hours: "8", holdEnds: "2026-12-16T16:00:00Z")
        let nudge = NudgeInfo(kind: .pass, title: "OriPass", body: "words", thread: NudgeInfo.noThread, ask: "a", options: [], renewal: renewal)
        #expect(try JSONDecoder().decode(NudgeInfo.self, from: JSONEncoder().encode(nudge)).renewal == renewal)
        var written = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(nudge)) as? [String: Any])
        written["renewal"] = nil
        #expect(try JSONDecoder().decode(NudgeInfo.self, from: JSONSerialization.data(withJSONObject: written)).renewal == nil)
    }

    @Test func aRequestOutlivesTheTripThroughICloud() throws {
        let request = try #require(PassRequest(line: Self.line))
        let ask = PassAsk(id: request.id, want: .approve(request), asked: .now)
        let key = SymmetricKey(size: .bits256)
        let box = try Seal.seal(ask, key: key, type: "Ask", name: RecordName.pass(request.id))
        let back = try Seal.open(PassAsk.self, from: box, key: key, type: "Ask", name: RecordName.pass(request.id))
        #expect(back.request?.message == request.message)
    }

    @Test func aSignatureByThePhonesKeyVerifiesOverOriPasssOwnCopy() throws {
        let request = try #require(PassRequest(line: Self.line))
        let phone = P256.Signing.PrivateKey()
        let signature = try phone.signature(for: request.message).derRepresentation
        let verified = try P256.Signing.ECDSASignature(derRepresentation: signature)
        #expect(phone.publicKey.isValidSignature(verified, for: request.message))
        var altered = request
        altered.words += " "
        #expect(!phone.publicKey.isValidSignature(verified, for: altered.message))
    }

    @Test func aLineMissingAFieldIsNoRequest() {
        var line = Self.line
        line["hostKey"] = nil
        #expect(PassRequest(line: line) == nil)
        line = Self.line
        line["nonce"] = Data(count: 16).base64EncodedString()
        #expect(PassRequest(line: line) == nil)
    }

    @Test func itsExpiryIsOriPasssClock() throws {
        let request = try #require(PassRequest(line: Self.line))
        #expect(request.expiry == Date(timeIntervalSince1970: 1_793_653_380))
        #expect(!request.expired(now: Date(timeIntervalSince1970: 1_793_653_379)))
        #expect(request.expired(now: Date(timeIntervalSince1970: 1_793_653_380)))
        var unreadable = request
        unreadable.expires = "soon"
        #expect(unreadable.expired(now: .distantPast))
    }

    @Test func theFirstLineSaysWhatItIsAndTheRestStaysAsSent() throws {
        let request = try #require(PassRequest(line: Self.line))
        #expect(request.statement == "OriCode wants to use an SSH key")
        #expect(request.statement + "\n" + request.particulars == request.words)
        let nudge = NudgeInfo(kind: .pass, title: "OriPass", body: request.words, thread: NudgeInfo.noThread, ask: request.id, options: [])
        #expect(nudge.subtitle == request.statement)
    }

    @Test func aFingerprintIsEightBytesInFours() {
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        let fingerprint = PassWire.fingerprint(of: key)
        #expect(fingerprint.replacingOccurrences(of: "-", with: "") == SHA256.hash(data: key).prefix(8).map { String(format: "%02X", $0) }.joined())
        #expect(fingerprint.split(separator: "-").map(\.count) == [4, 4, 4, 4])
    }

    @Test func aRegistrationIsTheNameAndTheKeyCounted() {
        let key = Data(repeating: 4, count: 65)
        let bytes = PassWire.registration(name: "iPhone", publicKey: key)
        let written: [UInt8] = Array("oripass.register.v1".utf8) + [0, 0, 0, 0, 6] + Array("iPhone".utf8) + [0, 0, 0, 65]
        #expect(bytes == Data(written) + key)
    }

    @Test func theCommandsComeBackAsTheyWent() throws {
        for action in [Command.Action.approve(request: "r", signature: Data([1, 2])), .renew(request: "r", signature: Data([3])), .deny(request: "r"),
                       .register(ask: "a", name: "iPhone", publicKey: Data([4]), proof: Data([5]))] {
            let back = try JSONDecoder().decode(Command.self, from: JSONEncoder().encode(Command(action)))
            #expect(back.action == action)
        }
    }

    @Test func aPassIsNamedApartFromAnAgentsAsk() {
        #expect(RecordName.isPass(RecordName.pass("6f1d")))
        #expect(!RecordName.isPass(RecordName.ask("6f1d")))
        #expect(RecordName.id(in: RecordName.pass("6f1d")) == "6f1d")
    }
}
