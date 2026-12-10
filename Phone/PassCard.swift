import Link
import SwiftUI

/// What OriPass would ask a finger for at the Mac, which only this phone's key can answer. No
/// agent asks it, so it has none of an agent's card: the icon's violet and OriPass's name, then
/// OriPass's words exactly as it sent them, its clock, and the yeses behind Face ID. Allow Once
/// signs the request's bytes as OP-88 says, and Renew, offered for a pass OriPass holds after its
/// end, signs OP-91's, which also stand the pass again; Deny signs nothing. Once OriPass has closed
/// it, the card says how in the buttons' place, for the minute the Mac keeps it up.
struct PassCard: View {
    @Environment(PhoneClient.self) private var store
    @Environment(Router.self) private var router
    let pass: PassAsk
    @State private var signing = false
    @State private var over = false
    @State private var declined: String?
    @State private var sentAt = 0
    /// Once Register has signed: the fingerprint to compare with OriPass's card on the Mac.
    @State private var fingerprint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill")
                    .font(.footnote)
                Text("OriPass")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let expiry = pass.request?.expiry, !over, pass.closed == nil {
                    Text(timerInterval: Date.now...max(expiry, .now), countsDown: true)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Ink.faint)
                }
            }
            .foregroundStyle(Ink.secondary)
            Group {
                if let request = pass.request {
                    words(request)
                } else {
                    registration
                }
            }
            .opacity(pass.closed == nil ? 1 : 0.55)
            if let renewal = pass.request?.renewal, pass.closed == nil {
                Text(renewal.line())
                    .font(.footnote)
                    .foregroundStyle(Ink.primary)
            }
            if let closing = pass.closed {
                ended(closing)
            } else {
                if let refused = declined ?? refusal {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                        if !refused.isEmpty { Text(refused) }
                    }
                    .font(.footnote)
                    .foregroundStyle(Ink.red)
                }
                buttons
            }
        }
        .padding(18)
        .background(Ink.pass, in: .rect(cornerRadius: 24, style: .continuous))
        .opacity(pass.closed == nil && (waiting || over) ? 0.5 : 1)
        .disabled(waiting || over || signing || pass.closed != nil)
        .sensoryFeedback(.impact(weight: .light), trigger: sentAt)
        .task(id: pass.request?.expires) { await expire() }
        // Allow Once or Renew on its notification opened the app here, and Face ID comes at once.
        .task(id: router.answering) {
            guard let tapped = router.answering, tapped.pass == pass.id else { return }
            router.answering = nil
            await yes(renew: tapped.renew)
        }
    }

    /// The first line as the statement, every line after it as it came, labels quieter.
    private func words(_ request: PassRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(request.statement)
                .font(.body.weight(.semibold))
                .foregroundStyle(Ink.primary)
            ForEach(Array(request.particulars.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                particular(String(line))
                    .font(.footnote)
                    .textSelection(.enabled)
            }
        }
    }

    private func particular(_ line: String) -> Text {
        guard let colon = line.range(of: ": ") else { return Text(line).foregroundStyle(Ink.secondary) }
        let value = String(line[colon.upperBound...])
        let shown = value.hasPrefix("SHA256:") ? Text(value).font(.system(.footnote, design: .monospaced)) : Text(value)
        return Text("\(Text(line[..<colon.upperBound]).foregroundStyle(Ink.faint))\(shown.foregroundStyle(Ink.secondary))")
    }

    private var registration: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Register this iPhone")
                .font(.body.weight(.semibold))
                .foregroundStyle(Ink.primary)
            if let fingerprint {
                Text(fingerprint)
                    .font(.system(.title3, design: .monospaced).weight(.medium))
                    .foregroundStyle(Ink.primary)
                    .textSelection(.enabled)
                Text("Compare with OriPass's card on your Mac.")
                    .font(.footnote)
                    .foregroundStyle(Ink.secondary)
            }
        }
    }

    /// How OriPass closed it, in the buttons' place: red only when it refused the answer.
    private func ended(_ closing: PassClosing) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if closing.failed { Image(systemName: "exclamationmark.circle.fill") }
            Text(closing.words)
        }
        .font(.subheadline)
        .foregroundStyle(closing.failed ? Ink.red : Ink.primary)
        .accessibilityElement(children: .combine)
    }

    /// Deny, then the yeses, the one that does most lit: Renew where OriPass offers it, which also
    /// answers this request, or else Allow Once.
    @ViewBuilder
    private var buttons: some View {
        if fingerprint == nil {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if let request = pass.request {
                    Button("Deny") { deny(request) }
                        .buttonStyle(.glass)
                    if request.renewal != nil {
                        Button("Allow Once") { Task { await yes(renew: false) } }
                            .buttonStyle(.glass)
                        Button {
                            Task { await yes(renew: true) }
                        } label: {
                            Label("Renew", systemImage: "faceid")
                        }
                        .lit()
                    } else {
                        Button {
                            Task { await yes(renew: false) }
                        } label: {
                            Label("Allow Once", systemImage: "faceid")
                        }
                        .lit()
                    }
                } else {
                    Button {
                        Task { await register() }
                    } label: {
                        Label("Register", systemImage: "faceid")
                    }
                    .lit()
                }
            }
            .controlSize(.regular)
            .lineLimit(1)
        }
    }

    // MARK: Answering

    private var answer: PhoneClient.Sent? {
        store.sent.values.filter {
            switch $0.action {
            case .approve(let id, _), .renew(let id, _), .deny(let id): id == pass.id
            case .register(let id, _, _, _): id == pass.id
            default: false
            }
        }.max { $0.at < $1.at }
    }

    /// Sent and not yet refused: on its way to the Mac, or handed to OriPass and waiting on its end.
    /// A registration stays answerable once its fingerprint shows.
    private var waiting: Bool {
        guard let answer, fingerprint == nil else { return false }
        return answer.state == .done || (answer.state == .waiting && !answer.undelivered())
    }

    private var refusal: String? {
        guard let answer, answer.undelivered() else { return nil }
        if case .refused(let reason) = answer.state { return reason }
        return ""
    }

    /// Allow Once or Renew: Face ID, then the signature over that answer's own bytes.
    private func yes(renew: Bool) async {
        guard let request = pass.request, !request.expired(), !signing, pass.closed == nil else { return }
        guard !renew || request.renewal != nil else { return }
        signing = true
        defer { signing = false }
        declined = nil
        do {
            let signature = try await PassKey.sign(renew ? request.renewMessage : request.message,
                                                   reason: renew ? request.renewReason : request.allowReason)
            // Past `expires` the phone refuses by itself, Face ID's time included.
            guard !request.expired() else { return over = true }
            if let old = answer { store.clear(old.id) }
            store.send(renew ? .renew(request: request.id, signature: signature) : .approve(request: request.id, signature: signature))
            sentAt += 1
        } catch PassKey.Failure.declined {
        } catch {
            declined = "Register this iPhone with OriPass again."
        }
    }

    private func deny(_ request: PassRequest) {
        if let old = answer { store.clear(old.id) }
        store.send(.deny(request: request.id))
        sentAt += 1
    }

    private func register() async {
        guard !signing else { return }
        signing = true
        defer { signing = false }
        declined = nil
        do {
            let name = String(store.deviceName.prefix(PassWire.longestName))
            let (key, proof) = try await PassKey.registration(name: name)
            store.send(.register(ask: pass.id, name: name, publicKey: key, proof: proof))
            fingerprint = PassWire.fingerprint(of: key)
            sentAt += 1
        } catch PassKey.Failure.declined {
        } catch {
            declined = ""
        }
    }

    private func expire() async {
        guard let expiry = pass.request?.expiry else { return }
        let left = expiry.timeIntervalSinceNow
        if left > 0 { try? await Task.sleep(for: .seconds(left)) }
        guard !Task.isCancelled else { return }
        over = true
    }
}
