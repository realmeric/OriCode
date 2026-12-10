#if DEBUG
import Foundation
import Link

/// OriPass on a made-up Mac: `-Screens oripass` puts OP-88's request at the head of home, `renew`
/// OP-91's for a pass OriPass holds, with Renew, `gone` the same one closed by OriPass itself,
/// `-PassEndAfter` seconds on or three, as `-PassEnd` says or as a caller hanging up would, with
/// `-PassEndReason` for a refusal, and `register` Settings › Phone's Register. `-PostPass YES` posts
/// the request's notification as the Mac's Nudge would make it, `-PostAfter` seconds on. What
/// the card sends is written to /tmp/oricode-oripass-sent.json with the request it answers, for a
/// script on the Mac to check the signature against OP-88's or OP-91's bytes with code of its own;
/// a moment on, the made-up Mac takes it and OriPass closes it.
extension Screens {
    static func passes(_ screen: String) -> [PassAsk]? {
        switch screen {
        case "oripass":
            let request = PassRequest(
                id: "6f1d2c3a-0b7e-4f10-9a55-3e1c7a2b9d04", nonce: Data(0..<32), act: "stranger",
                words: "OriCode wants to connect to buzul\nKey: Sunucu anahtarı\nGoing to: buzul\nHost key: SHA256:DemoDemoDemoDemoDemoDemoDemoDemoDemoDemoDem\nAsked by: ssh › zsh › claude › OriCode",
                app: "OriCode", appID: "com.realmeric.oricode", key: "Sunucu anahtarı", keyFingerprint: "SHA256:KeyDemoKeyDemoKeyDemoKeyDemoKeyDemoKeyDemoK",
                host: "buzul", hostKey: "SHA256:DemoDemoDemoDemoDemoDemoDemoDemoDemoDemoDem",
                expires: Date.now.addingTimeInterval(UserDefaults.standard.double(forKey: "PassLife").nonZero ?? 120).formatted(.iso8601))
            return [PassAsk(id: request.id, want: .approve(request), asked: .now)]
        case "renew", "gone":
            let request = PassRequest(
                id: "0c3e9f1a-7d42-4b8e-a1f6-52d9e0b7c813", nonce: Data(32..<64), act: "commit",
                words: "OriCode wants to sign a git commit\nKey: Sunucu anahtarı\nAsked by: ssh-keygen › git › zsh › claude › OriCode\nIts pass ended at 03:00 and is held until 16 December, 19:00",
                app: "OriCode", appID: "com.realmeric.oricode", key: "Sunucu anahtarı", keyFingerprint: "SHA256:KeyDemoKeyDemoKeyDemoKeyDemoKeyDemoKeyDemoK",
                host: "", hostKey: "",
                expires: Date.now.addingTimeInterval(UserDefaults.standard.double(forKey: "PassLife").nonZero ?? 600).formatted(.iso8601),
                renewFor: "8", holdEnds: "2026-12-16T16:00:00Z")
            return [PassAsk(id: request.id, want: .approve(request), asked: .now)]
        case "register":
            return [PassAsk(id: "register-1", want: .register, asked: .now)]
        default:
            return nil
        }
    }

    @MainActor
    static func answer(_ passes: [PassAsk], in store: PhoneClient) {
        store.showForScreenshots(passes)
        watch(passes, in: store)
        if UserDefaults.standard.bool(forKey: "PostPass"), let pass = passes.first, let request = pass.request {
            let nudge = NudgeInfo(kind: .pass, title: "OriPass", body: request.words, thread: NudgeInfo.noThread, ask: pass.id, options: [],
                                  renewal: request.renewal)
            Task { await post(nudge) }
        }
        guard UserDefaults.standard.string(forKey: "Screens") == "gone", let pass = passes.first else { return }
        let defaults = UserDefaults.standard
        let closing = PassClosing(outcome: defaults.string(forKey: "PassEnd") ?? "gone", reason: defaults.string(forKey: "PassEndReason"))
        Task {
            try? await Task.sleep(for: .seconds(defaults.double(forKey: "PassEndAfter").nonZero ?? 3))
            store.closeForScreenshots(pass.id, closing)
        }
    }

    @MainActor
    private static func watch(_ passes: [PassAsk], in store: PhoneClient) {
        let sent = withObservationTracking { store.sent } onChange: {
            Task { @MainActor in watch(passes, in: store) }
        }
        for command in sent.values where command.state == .waiting {
            let out: [String: Any]
            switch command.action {
            case .approve(let id, let signature), .renew(let id, let signature):
                guard let request = passes.first(where: { $0.id == id })?.request else { continue }
                out = ["type": command.action.isRenew ? "renew" : "approve", "id": id, "signature": signature.base64EncodedString(),
                       "publicKey": (try? PassKey.publicKey().base64EncodedString()) ?? "",
                       "request": ["id": request.id, "nonce": request.nonce.base64EncodedString(), "act": request.act, "words": request.words, "app": request.app,
                                   "appID": request.appID, "key": request.key, "keyFingerprint": request.keyFingerprint, "host": request.host,
                                   "hostKey": request.hostKey, "expires": request.expires, "renewFor": request.renewFor, "holdEnds": request.holdEnds]]
            case .deny(let id):
                out = ["type": "deny", "id": id]
            case .register(_, let name, let publicKey, let proof):
                out = ["type": "register", "name": name, "publicKey": publicKey.base64EncodedString(), "proof": proof.base64EncodedString()]
            default:
                continue
            }
            try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]).write(to: URL(filePath: "/tmp/oricode-oripass-sent.json"))
            let id = command.id
            Task {
                try? await Task.sleep(for: .seconds(command.action.isRegister ? 6 : 1.5))
                store.settleForScreenshots(id)
            }
        }
    }
}

private extension Command.Action {
    var isRegister: Bool {
        if case .register = self { true } else { false }
    }

    var isRenew: Bool {
        if case .renew = self { true } else { false }
    }
}

private extension Double {
    var nonZero: Double? { self == 0 ? nil : self }
}
#endif
