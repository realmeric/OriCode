import AppKit
import CloudKit
import CryptoKit
import Foundation
import Link
import SwiftData

/// A thread's whole conversation for the phone, published only while a phone watches it. A phone
/// takes a lease with a command and says so again every minute; while one is live its thread's
/// newest pages are written at most every two seconds as they change, and earlier ones as the
/// phone asks for them. When the last lease on a thread ends, its pages leave iCloud. With no
/// lease nothing here runs and nothing waits: a change to the transcript is what starts a write,
/// and the one timer is for the end of the lease.
extension PhoneLink {
    /// A thread being watched: where its pages stand, for as long as a lease lasts and no longer.
    struct TalkBook {
        /// The items each finished page holds, oldest first.
        var finished: [Range<Int>] = []
        /// The earliest page a phone has asked for.
        var from: Int?
        /// A digest of each page written, by page, so a page written once isn't written again.
        var written: [Int: Data] = [:]
        /// The pictures in iCloud, by id, and those on their way.
        var pictures: Set<String> = []
        var making: Set<String> = []
        /// When iCloud last refused each picture it refused: one isn't made and sent again within a
        /// minute, which a streaming page would otherwise ask for every step.
        var refused: [String: ContinuousClock.Instant] = [:]
        /// The thread's items as read from its stored events, while it isn't in memory.
        var stored: [Item]?
        var reading = false
        var folding = false
        /// It changed during a fold, which is folded again after.
        var again = false
    }

    struct TalkState {
        var leases = Leases()
        var books: [UUID: TalkBook] = [:]
        var ending: Task<Void, Never>?
        var waiting: Task<Void, Never>?
        var lastWrite = ContinuousClock.now - .seconds(60)
        /// Where the requests stood when the first lease began, for the log of what rule 6 costs.
        var began: (at: ContinuousClock.Instant, requests: Int)?
        /// Replies' drawings as the phone gets them, by id, and those WebKit is making.
        var drawn: [String: PhonePicture.Drawn] = [:]
        var drawing: Set<String> = []
        /// Pictures to write, one at a time, and the writing.
        var pictures: [(thread: UUID, picture: TalkPicture, source: PhonePicture.Source)] = []
        var picturing: Task<Void, Never>?
    }

    /// A page's name for every page in iCloud, which `write` must not take for what left the set.
    var talkNames: Set<String> {
        Set(talk.books.flatMap { thread, book in
            book.written.keys.map { RecordName.talk(thread, page: $0) } + book.pictures.map { RecordName.picture(thread, $0) }
        })
    }

    // MARK: The lease

    func watched(_ thread: UUID, from: Int?, opening: Bool, by phone: String, said: Date) {
        guard talk.leases.take(thread, phone: phone, said: said) else { return }
        let new = talk.books[thread] == nil
        var book = talk.books[thread] ?? TalkBook()
        // Whatever the phone held went with its screen: what it asks for now goes out again.
        if opening {
            book.written = book.written.mapValues { _ in Data() }
            book.from = nil
        }
        if let from { book.from = min(book.from ?? from, from) }
        talk.books[thread] = book
        leasesChanged()
        if new || opening || from != nil { publishTalk() }
    }

    func unwatched(by phone: String, said: Date) {
        guard talk.leases.take(nil, phone: phone, said: said) else { return }
        leasesChanged()
    }

    /// Books with no lease left close, and the one timer is set for the next lease to lapse.
    private func leasesChanged() {
        talk.ending?.cancel()
        talk.ending = nil
        let left = talk.leases.threads
        for (thread, book) in talk.books where !left.contains(thread) {
            pageIDs(thread, book).forEach(delete)
            talk.books[thread] = nil
            Self.logger.notice("a lease ended, \(book.written.count) pages and \(book.pictures.count) pictures out of iCloud")
        }
        if left.isEmpty {
            talk.drawn = [:]
            talk.pictures = []
        }
        sendNow()
        if left.isEmpty, let began = talk.began {
            let seconds = (ContinuousClock.now - began.at).components.seconds
            let requests = (sync?.requests ?? 0) - began.requests
            Self.logger.notice("watched for \(seconds)s, \(requests) requests")
            talk.began = nil
        } else if talk.began == nil, !left.isEmpty {
            talk.began = (.now, sync?.requests ?? 0)
            Self.logger.notice("a phone is watching")
        }
        pace(asking: !sentAsks.isEmpty, working: model?.conversations.values.contains { $0.working } == true)
        guard let end = talk.leases.nextEnd else { return }
        talk.ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            talk.leases.expire()
            leasesChanged()
        }
    }

    /// Asleep or closed: every lease is over, and these go straight out with the Mac's state.
    func endingTalk() -> [CKRecord.ID] {
        let pages = talk.books.flatMap { pageIDs($0, $1) }
        talk.ending?.cancel()
        talk.waiting?.cancel()
        talk.picturing?.cancel()
        talk = TalkState()
        return pages
    }

    /// Sealed again with a new key, or into a zone made again.
    func republishTalk() {
        talk.books = talk.books.mapValues { book in
            var book = book
            book.written = book.written.mapValues { _ in Data() }
            book.pictures = []
            return book
        }
        publishTalk()
    }

    private func pageIDs(_ thread: UUID, _ book: TalkBook) -> [CKRecord.ID] {
        guard let keys else { return [] }
        let names = book.written.keys.map { RecordName.talk(thread, page: $0) } + book.pictures.map { RecordName.picture(thread, $0) }
        return names.map { CKRecord.ID(recordName: $0, zoneID: keys.zone) }
    }

    // MARK: Publishing

    /// Reads every watched transcript, which is what its next change will be heard by, and writes
    /// what changed. Reading a transcript isn't copying it: `items` and `live` are only touched.
    private func publishTalk() {
        guard running else { return }
        talk.lastWrite = .now
        let threads = talk.leases.threads
        withObservationTracking {
            for thread in threads {
                guard let conversation = model?.conversations[thread] else { continue }
                _ = conversation.items
                _ = conversation.live.text
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.talkChanged() }
        }
        for thread in threads { publish(thread) }
    }

    private func talkChanged() {
        guard talk.waiting == nil, !talk.leases.threads.isEmpty else { return }
        let wait = Self.window - (ContinuousClock.now - talk.lastWrite)
        talk.waiting = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, let self else { return }
            talk.waiting = nil
            publishTalk()
        }
    }

    /// Folded off the main thread, from a copy of the transcript: the Mac's frames aren't for this.
    private func publish(_ thread: UUID) {
        guard var book = talk.books[thread], let model, let chat = model.chat(withID: thread) else { return }
        guard !book.folding else {
            talk.books[thread]?.again = true
            return
        }
        let items: [Item]
        if let conversation = model.conversations[thread] {
            // In memory now, where it was read from the store: its items may stand apart from
            // those, so its pages are cut afresh, and written where they differ.
            if book.stored != nil {
                book.stored = nil
                book.finished = []
            }
            items = conversation.items
        } else if let stored = book.stored {
            items = stored
        } else {
            return readStored(thread)
        }
        // What the thread that opened this one told it is no message of the user's.
        let task = chat.openedBy == nil ? nil : items.first { if case .user = $0 { true } else { false } }?.id
        let written = Set(book.written.filter { !$0.value.isEmpty }.keys)
        let fold = TalkFold.Request(thread: thread, items: items, finished: book.finished, from: book.from, written: written, task: task, cwd: chat.cwd,
                                    drawn: talk.drawn)
        book.folding = true
        book.again = false
        talk.books[thread] = book
        Task {
            let folded = await Task.detached(priority: .utility) { TalkFold.fold(fold) }.value
            took(folded, for: thread)
        }
    }

    private func took(_ folded: TalkFold.Result, for thread: UUID) {
        guard var book = talk.books[thread], let keys else { return }
        book.folding = false
        book.finished = folded.finished
        var wrote = false
        for page in folded.pages {
            guard let data = try? Self.coder.encode(page) else { continue }
            let digest = Data(SHA256.hash(data: data))
            guard book.written[page.index] != digest, let record = record(RecordType.thread, RecordName.talk(thread, page: page.index)) else { continue }
            try? record.seal(page, key: keys.state)
            put(record)
            book.written[page.index] = digest
            wrote = true
        }
        for picture in folded.pages.flatMap({ $0.lines.flatMap { $0.pictures ?? [] } })
        where !book.pictures.contains(picture.id) && !book.making.contains(picture.id)
            && book.refused[picture.id].map({ ContinuousClock.now - $0 > .seconds(60) }) ?? true {
            guard let source = folded.sources[picture.id] else { continue }
            book.making.insert(picture.id)
            talk.pictures.append((thread, picture, source))
        }
        let again = book.again
        talk.books[thread] = book
        if wrote { sendNow() }
        draw(folded.drawings)
        writePictures()
        if again { publish(thread) }
    }

    // MARK: Pictures

    /// A reply's drawings, made by the transcript's own WebKit press and taken to PNG off the main
    /// thread; a page shows one once it's made, and the code where WebKit refused it.
    private func draw(_ drawings: [String: String]) {
        for (id, svg) in drawings where talk.drawn[id] == nil && !talk.drawing.contains(id) {
            talk.drawing.insert(id)
            Task {
                let image = await DrawingPress.shared.draw(svg)
                let pixels = image.flatMap { $0.representations.lazy.compactMap { ($0 as? NSBitmapImageRep)?.cgImage }.first }.map(Pixels.init)
                let drawn = await Task.detached(priority: .utility) { pixels.map { PhonePicture.drawing($0.image, id: id) } ?? .refused }.value
                talk.drawing.remove(id)
                guard !talk.leases.threads.isEmpty else { return }
                talk.drawn[id] = drawn
                publishTalk()
            }
        }
    }

    /// A drawing's pixels, handed off the main thread to be made into PNG.
    private struct Pixels: @unchecked Sendable {
        let image: CGImage
    }

    /// Each picture in a request of its own, one after another: a few together could pass what a
    /// request carries, and the pages shouldn't wait behind them.
    private func writePictures() {
        guard talk.picturing == nil, !talk.pictures.isEmpty else { return }
        talk.picturing = Task { [weak self] in
            while let next = self?.talk.pictures.first {
                self?.talk.pictures.removeFirst()
                await self?.write(next.picture, from: next.source, for: next.thread)
            }
            self?.talk.picturing = nil
        }
    }

    private func write(_ picture: TalkPicture, from source: PhonePicture.Source, for thread: UUID) async {
        defer { talk.books[thread]?.making.remove(picture.id) }
        guard talk.books[thread] != nil, let sync, let keys else { return }
        let bytes = await Task.detached(priority: .utility) { PhonePicture.make(source) }.value
        let record = CKRecord(recordType: RecordType.thread, recordID: CKRecord.ID(recordName: RecordName.picture(thread, picture.id), zoneID: keys.zone))
        let spill = FileManager.default.temporaryDirectory.appending(path: "\(Build.folder) Phone \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: spill) }
        guard let bytes, talk.books[thread] != nil, (try? record.seal(picture: bytes, key: keys.state, spill: spill)) != nil else { return }
        await making?.value
        do {
            if let error = try await sync.write(saving: [record], deleting: []).values.first { throw error }
            near?.tell()
        } catch {
            Self.logger.error("couldn't write a picture: \(error.localizedDescription, privacy: .public)")
            talk.books[thread]?.refused[picture.id] = .now
            return
        }
        // The lease ended while it went up: it comes straight out again.
        guard talk.books[thread] != nil else {
            _ = try? await sync.write(saving: [], deleting: [record.recordID])
            return
        }
        talk.books[thread]?.pictures.insert(picture.id)
    }

    /// What the Mac reads back of a picture it wrote: nothing kept, and one no lease holds, left
    /// from before a quit say, deleted.
    func readBack(picture record: CKRecord, thread: UUID, id: String) {
        if let file = (record[Field.file] as? CKAsset)?.fileURL { try? FileManager.default.removeItem(at: file) }
        guard let book = talk.books[thread], book.pictures.contains(id) || book.making.contains(id) else { return delete(record.recordID) }
    }

    /// A thread that isn't in memory stays out of it: its events are read and folded on a context
    /// of their own, which a long thread would otherwise cost the main thread as a replay.
    private func readStored(_ thread: UUID) {
        guard talk.books[thread]?.reading == false, let container = model?.context.container else { return }
        talk.books[thread]?.reading = true
        Task {
            let items = await Task.detached(priority: .utility) {
                TalkFold.items(of: (try? StoredEvent.read(thread, from: ModelContext(container))) ?? [])
            }.value
            guard talk.books[thread] != nil else { return }
            talk.books[thread]?.reading = false
            talk.books[thread]?.stored = items
            publishTalk()
        }
    }
}

/// A transcript as the phone's lines, in pages. Nothing here reads the model, so it can run off
/// the main thread on a copy of the items.
enum TalkFold {
    struct Request: @unchecked Sendable {
        let thread: UUID
        let items: [Item]
        let finished: [Range<Int>]
        let from: Int?
        let written: Set<Int>
        let task: UUID?
        let cwd: String
        var drawn: [String: PhonePicture.Drawn] = [:]
    }

    struct Result: Sendable {
        var finished: [Range<Int>]
        var pages: [TalkPage]
        /// Where each picture the pages show comes from.
        var sources: [String: PhonePicture.Source] = [:]
        /// Drawings the pages would show once made, by id.
        var drawings: [String: String] = [:]
    }

    /// A line, and what's needed to cut a page after it.
    struct Folded {
        let line: TalkLine
        /// Where the items after it start.
        let through: Int
        /// Whether its words can no longer change: nothing's still out on it, nothing waits.
        let settled: Bool
        var shown = Shown()
    }

    /// The pictures a line shows, where each comes from, and the drawings it waits on.
    struct Shown {
        var pictures: [TalkPicture] = []
        var sources: [String: PhonePicture.Source] = [:]
        var drawings: [String: String] = [:]

        mutating func add(_ source: PhonePicture.Source, id: String) {
            guard pictures.count < TalkPicture.perLine, sources[id] == nil, let size = PhonePicture.size(of: source) else { return }
            pictures.append(TalkPicture(id: id, width: size.width, height: size.height))
            sources[id] = source
        }
    }

    /// Where a fold reads pictures from: the thread's sent ones, and the drawings made so far.
    struct Scope {
        var task: UUID?
        var cwd: String
        var thread: UUID?
        var drawn: [String: PhonePicture.Drawn] = [:]
    }

    static let callLength = 160
    static let callsKept = 40

    /// Pages from where the finished ones end are cut again. A page goes among the finished once
    /// it's full, nothing in it can change and a page follows it, so what's folded each time is
    /// what the thread has said since. The pages that come back are those since then, and those
    /// asked for that weren't written yet.
    static func fold(_ request: Request) -> Result {
        var finished = request.finished
        var pages: [TalkPage] = []
        var sources: [String: PhonePicture.Source] = [:]
        let scope = Scope(task: request.task, cwd: request.cwd, thread: request.thread, drawn: request.drawn)
        let start = finished.last?.upperBound ?? 0
        let lines = lines(of: request.items[min(start, request.items.count)...], in: scope)
        let cuts = Talk.cut(lines.map(\.line))
        let firstNew = finished.count
        var next = firstNew
        var kept = start
        var open = false
        for (place, cut) in cuts.enumerated() {
            let page = lines[cut]
            if !open, place < cuts.count - 1, page.allSatisfy(\.settled), let last = page.last {
                finished.append(kept..<last.through)
                kept = last.through
            } else {
                open = true
            }
            pages.append(TalkPage(thread: request.thread, index: next, lines: page.map(\.line)))
            next += 1
        }
        let wanted = max(0, min(request.from ?? .max, next - Talk.openingPages))
        // Kept to the pages wanted, by a phone that hasn't read further up.
        pages.removeAll { $0.index < wanted }
        for (offset, cut) in cuts.enumerated() where firstNew + offset >= wanted {
            for folded in lines[cut] { sources.merge(folded.shown.sources) { $1 } }
        }
        for index in wanted..<max(wanted, firstNew) where !request.written.contains(index) {
            let range = finished[index]
            let held = Self.lines(of: request.items[min(range.lowerBound, request.items.count)..<min(range.upperBound, request.items.count)], in: scope)
            pages.append(TalkPage(thread: request.thread, index: index, lines: held.map(\.line)))
            for folded in held { sources.merge(folded.shown.sources) { $1 } }
        }
        let drawings = lines.reduce(into: [String: String]()) { all, folded in all.merge(folded.shown.drawings) { $1 } }
        return Result(finished: finished, pages: pages, sources: sources, drawings: drawings)
    }

    /// The items as the transcript folds them, thinking left out: Settings can leave it out on the
    /// Mac, and the phone has less room still.
    static func lines(of items: ArraySlice<Item>, task: UUID?, cwd: String) -> [Folded] {
        lines(of: items, in: Scope(task: task, cwd: cwd))
    }

    static func lines(of items: ArraySlice<Item>, in scope: Scope) -> [Folded] {
        let places = Dictionary(items.indices.map { (items[$0].id, $0) }, uniquingKeysWith: { $1 })
        let entries = TranscriptEntry.fold(items, thinking: false)
        return entries.enumerated().compactMap { index, entry in
            guard var line = line(of: entry, task: scope.task, cwd: scope.cwd) else { return nil }
            let shown = pictures(of: entry, in: scope)
            if !shown.pictures.isEmpty { line.pictures = shown.pictures }
            // The last entry can still grow: a reply streaming, a run going on. A reply whose
            // drawing is being made is cut again once it's made.
            let settled = index < entries.count - 1 && settled(entry) && shown.drawings.isEmpty
            return Folded(line: line, through: (places[entry.last.id] ?? items.endIndex - 1) + 1, settled: settled, shown: shown)
        }
    }

    /// What an entry shows as pictures: a message's, the pictures a call or a run of them read,
    /// a reply's drawings once made.
    private static func pictures(of entry: TranscriptEntry, in scope: Scope) -> Shown {
        var shown = Shown()
        let items: [Item] = switch entry {
        case .item(let item): [item]
        case .run(let run): run
        }
        for item in items {
            switch item {
            case .user(let message, _, let images, _):
                for index in images.indices {
                    let kept = scope.thread.flatMap { SentPictures.standard.find(thread: $0, message: message, index: index) }
                    shown.add(kept.map(PhonePicture.Source.file) ?? .bytes(images[index]), id: TalkPicture.id("sent\n\(message)\n\(index)"))
                }
            case .tool(_, let call):
                guard let file = picture(readBy: call, cwd: scope.cwd),
                      let about = try? FileManager.default.attributesOfItem(atPath: file.path) else { continue }
                let changed = (about[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                shown.add(.file(file), id: TalkPicture.id("file\n\(file.path)\n\(changed)\n\(about[.size] as? Int ?? 0)"))
            case .text(_, let text) where text.range(of: "svg", options: .caseInsensitive) != nil:
                for block in Reply.split(text) {
                    guard let drawing = Drawing.source(of: block), drawing.closed else { continue }
                    let id = TalkPicture.drawing(drawing.svg)
                    switch scope.drawn[id] {
                    case .made(let picture, let png):
                        shown.pictures.append(picture)
                        shown.sources[id] = .made(png)
                    case .refused:
                        break
                    case nil:
                        shown.drawings[id] = drawing.svg
                    }
                }
            default:
                break
            }
        }
        return shown
    }

    /// The file a call read, when it read a picture.
    static func picture(readBy call: ToolCall, cwd: String) -> URL? {
        guard call.kind == .read, call.result != nil, !call.isError, let file = call.file, !file.isEmpty else { return nil }
        let path = NSString(string: file).expandingTildeInPath
        let url = path.hasPrefix("/") ? URL(filePath: path) : URL(filePath: cwd, directoryHint: .isDirectory).appending(path: path)
        return PhonePicture.kinds.contains(url.pathExtension.lowercased()) ? url : nil
    }

    private static func settled(_ entry: TranscriptEntry) -> Bool {
        let items: [Item]
        switch entry {
        case .item(let item): items = [item]
        case .run(let run): items = run
        }
        return items.allSatisfy { item in
            switch item {
            case .tool(_, let call): call.result != nil || call.isError
            case .ask(_, let ask): ask.state != .waiting
            default: true
            }
        }
    }

    private static func line(of entry: TranscriptEntry, task: UUID?, cwd: String) -> TalkLine? {
        switch entry {
        case .run(let run):
            let calls = run.compactMap { item -> ToolCall? in if case .tool(_, let call) = item { call } else { nil } }
            return TalkLine(
                id: entry.id.uuidString, kind: .tools, text: ToolSummary.run(calls), count: calls.count,
                calls: ToolRunRow.collapsed(run).prefix(callsKept).compactMap { item in
                    if case .tool(_, let call) = item { String(ToolSummary.line(for: call, cwd: cwd).prefix(callLength)) } else { nil }
                },
                failed: calls.count { $0.isError && !$0.stopped })
        case .item(let item):
            return line(of: item, task: task, cwd: cwd)
        }
    }

    private static func line(of item: Item, task: UUID?, cwd: String) -> TalkLine? {
        let id = item.id.uuidString
        switch item {
        case .user(let message, let text, let images, _):
            return TalkLine(id: id, kind: message == task ? .task : .mine, text: String(text.prefix(Talk.messageLength)), count: images.count)
        case .text(_, let text):
            guard !text.isEmpty else { return nil }
            return TalkLine(id: id, kind: .agent, text: bounded(text))
        case .tool(_, let call):
            // A plan shows on its card on the Mac, and a phone's thread has its step.
            guard call.kind != .plan else { return nil }
            return TalkLine(id: id, kind: .tools, text: String(ToolSummary.line(for: call, cwd: cwd).prefix(callLength)), count: 1, failed: call.isError && !call.stopped ? 1 : 0)
        case .ask(_, let ask):
            guard !ask.shownElsewhere else { return nil }
            return TalkLine(id: id, kind: .ask, text: ask.state == .waiting ? "" : ask.settledLine(cwd: cwd), ask: ask.requestId)
        case .note(_, let text):
            return TalkLine(id: id, kind: .note, text: bounded(text))
        case .limited:
            return TalkLine(id: id, kind: .note, text: "Stopped by a limit")
        case .shell(_, let run):
            return TalkLine(id: id, kind: .tools, text: String("Ran \(ToolSummary.firstLine(run.command))".prefix(callLength)), count: 1, failed: (run.exitCode ?? 0) != 0 ? 1 : 0)
        case .thinking, .footer, .nearLimit, .opened, .suggested, .act, .changed, .woke:
            return nil
        }
    }

    /// A reply cut where no record could carry it, and nowhere else.
    private static func bounded(_ text: String) -> String {
        text.utf8.count <= Talk.lineBytes ? text : String(text.prefix(Talk.lineBytes / 4))
    }

    /// A stored thread's items as a replay makes them, for what the phone draws, without the
    /// conversation a replay would make on the main thread. What an event adds to no line is left
    /// out; what ends a run of calls on the Mac ends it here.
    static func items(of events: [StoredEvent]) -> [Item] {
        var items: [Item] = []
        var calls: [String: Int] = [:]
        var asks: [String: Int] = [:]
        for event in events {
            guard let body = event.body else { continue }
            let id = event.id
            switch event.kind {
            case "user":
                let images = body["images"]?.array?.compactMap { $0.string.flatMap { Data(base64Encoded: $0) } } ?? []
                items.append(.user(id: id, text: body["text"]?.string ?? "", images: images, midTurn: body["midTurn"]?.bool ?? false))
            case "wake":
                items.append(.woke(id: id))
            case "text":
                items.append(.text(id: id, text: body["delta"]?.string ?? ""))
            case "tool.use":
                let name = body["name"]?.string ?? ""
                let call = ToolCall(toolUseId: body["toolUseId"]?.string ?? "", name: name, input: body["input"] ?? .null, declared: ToolKind(body["kind"], tool: name), view: body["view"] ?? .null)
                calls[call.toolUseId] = items.count
                items.append(.tool(id: id, call: call))
            case "tool.result":
                guard let index = body["toolUseId"]?.string.flatMap({ calls[$0] }), case .tool(let item, var call) = items[index] else { break }
                call.result = ""
                call.isError = body["isError"]?.bool ?? false
                items[index] = .tool(id: item, call: call)
            case "ask":
                let tool = body["tool"]?.string ?? ""
                let request = body["requestId"]?.string ?? ""
                asks[request] = items.count
                items.append(.ask(id: id, ask: PendingAsk(
                    requestId: request, kind: body["kind"]?.string ?? "permission", tool: tool, input: body["input"] ?? .null,
                    options: body["options"], state: .cancelled, toolUseId: body["toolUseId"]?.string,
                    declared: ToolKind(body["toolKind"], tool: tool), view: body["view"] ?? .null,
                    agentID: body["agentId"]?.string, staged: body["worker"] == nil && body["agentId"]?.string != nil)))
            case "answer":
                guard let index = body["requestId"]?.string.flatMap({ asks[$0] }), case .ask(let item, var ask) = items[index] else { break }
                ask.state = body["allow"]?.bool == true ? .allowed : .denied
                ask.answeredBy = body["by"]?.string
                items[index] = .ask(id: item, ask: ask)
            case "turn.done":
                items.append(.footer(id: id, footer: TurnFooter(durationMs: 0, costUSD: 0, stopReason: body["stopReason"]?.string ?? "")))
            case "error", "note":
                items.append(.note(id: id, text: body["message"]?.string ?? body["text"]?.string ?? ""))
            case "compacted":
                items.append(.note(id: id, text: "Compacted the conversation."))
            case "limited":
                items.append(.limited(id: id, resetsAt: .now, window: nil))
            case "shell":
                items.append(.shell(id: id, run: ShellRun(command: body["command"]?.string ?? "", folder: "")))
            case "thread.act", "thread.overlap", "thread.suggested", "head.changed":
                items.append(.suggested(id: id, title: "", prompt: ""))
            default:
                break
            }
        }
        return items
    }
}
