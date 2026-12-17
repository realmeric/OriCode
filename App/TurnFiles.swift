import Foundation

/// The files a turn made that a person opens rather than reads as a change, which the end of its
/// reply lists. A file counts when the turn named it, as an edit tool's path, in a command, in what
/// a command or another tool said, or in the reply; when it was written during the turn; and when
/// it's of a kind that's opened. A document, a picture, a recording or an archive counts anywhere.
/// Markdown, text, CSV and HTML count only outside a git repository, since inside one they're
/// changes the diff cards and the review show. Nothing under a temporary, hidden or dependency's
/// folder counts.
enum TurnFiles {
    static let opened: Set<String> = [
        "pdf", "doc", "docx", "rtf", "pages", "odt", "xls", "xlsx", "numbers", "ods", "ppt", "pptx", "key", "odp", "epub",
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tif", "tiff", "bmp", "svg", "psd",
        "mp3", "m4a", "wav", "aiff", "flac", "mp4", "mov", "m4v", "webm", "mkv", "zip", "dmg", "7z", "tgz", "gz", "pkg",
    ]
    static let text: Set<String> = ["md", "markdown", "txt", "csv", "tsv", "html", "htm"]
    /// Folders whose files are a tool's own, never a turn's work.
    private static let vendored: Set<String> = ["node_modules", "__pycache__", "DerivedData", "site-packages", "Caches"]
    /// Both ways, since resolving a path takes "/private" off the front.
    static let temporary = ["/tmp/", "/var/folders/", "/private/tmp/", "/private/var/folders/"]

    /// A file as the card lists it: where it is, and its kind in Finder's words, read once with it.
    struct File: Hashable, Sendable {
        let path: String
        let kind: String

        var json: JSON { ["path": .string(path), "kind": .string(kind)] }

        init(path: String, kind: String) {
            self.path = path
            self.kind = kind
        }

        init?(_ json: JSON) {
            guard let path = json["path"]?.string else { return nil }
            self.init(path: path, kind: json["kind"]?.string ?? "")
        }
    }

    /// A path ending in one of the kinds: in quotes or backticks, a Markdown link's target, or bare
    /// with its spaces escaped as a shell writes them. Each is held to 255 characters, so a long run
    /// without a space costs a bounded backtrack.
    private static let pattern: NSRegularExpression = {
        let end = "\\.(?:" + opened.union(text).sorted { $0.count > $1.count }.joined(separator: "|") + ")"
        let quoted = ["\"", "'", "`"].map { "\($0)([^\($0)\\n]{1,255}?\(end))\($0)" }
        let link = "\\]\\(<?([^)>\\n]{1,255}?\(end))>?\\)"
        let bare = "((?:\\\\ |[^\\s\"'`()<>\\[\\]{}|;&,*=:]){1,255}?\(end))(?!\\w)"
        return try! NSRegularExpression(pattern: (quoted + [link, bare]).joined(separator: "|"), options: .caseInsensitive)
    }()

    /// The files made by a turn that began at `since`: `paths` an edit tool wrote, and whatever
    /// `said` names, absolute and in the order first named. It reads the disk, so it runs off the
    /// main thread.
    nonisolated static func made(paths: [String], said: [String], cwd: String, since: Date, temporary: [String] = temporary) -> [File] {
        let cwd = (cwd as NSString).resolvingSymlinksInPath
        var seen = Set<String>()
        var repositories: [String: Bool] = [:]
        var made: [File] = []
        for name in paths + said.flatMap(named(in:)) {
            let path = resolve(name, cwd: cwd)
            let kind = (path as NSString).pathExtension.lowercased()
            guard seen.insert(path).inserted, opened.contains(kind) || text.contains(kind), !aside(path, cwd: cwd, temporary: temporary),
                  let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .localizedTypeDescriptionKey]),
                  values.isRegularFile == true, let written = values.contentModificationDate, written >= since
            else { continue }
            if !opened.contains(kind), inRepository(path, known: &repositories) { continue }
            made.append(File(path: path, kind: values.localizedTypeDescription ?? kind.uppercased()))
        }
        return made
    }

    /// The paths of the kinds `text` names, as written there.
    nonisolated static func named(in text: String) -> [String] {
        var named: [String] = []
        // shortcut: a line over 4,096 characters is skipped as a blob, base64 say; a path printed
        // inside one is missed.
        for line in text.split(separator: "\n") where line.utf16.count <= 4096 && line.contains(".") {
            let line = String(line)
            for match in pattern.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                guard let range = (1..<match.numberOfRanges).lazy.map(match.range(at:)).first(where: { $0.location != NSNotFound }),
                      let found = Range(range, in: line)
                else { continue }
                named.append(line[found].replacingOccurrences(of: "\\ ", with: " "))
            }
        }
        return named
    }

    /// A path as named, absolute: a file URL's, from the home folder for "~", from `cwd` when relative.
    private static func resolve(_ named: String, cwd: String) -> String {
        var path = named
        if path.hasPrefix("file://") { path = URL(string: path)?.path ?? String(path.dropFirst(7)) }
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        } else if !path.hasPrefix("/") {
            path = cwd + "/" + path
        }
        return (path as NSString).resolvingSymlinksInPath
    }

    /// Under a temporary folder, or a hidden or dependency's folder below the thread's own.
    private static func aside(_ path: String, cwd: String, temporary: [String]) -> Bool {
        if temporary.contains { path.hasPrefix($0) } { return true }
        let root = cwd.hasSuffix("/") ? cwd : cwd + "/"
        let below = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
        return (below as NSString).pathComponents.contains { $0.hasPrefix(".") || vendored.contains($0) }
    }

    /// Whether a folder above `path` holds a `.git`, each folder's answer kept for the next path.
    private static func inRepository(_ path: String, known: inout [String: Bool]) -> Bool {
        var asked: [String] = []
        var folder = (path as NSString).deletingLastPathComponent
        var found = false
        while folder.count > 1 {
            if let answer = known[folder] {
                found = answer
                break
            }
            asked.append(folder)
            if FileManager.default.fileExists(atPath: folder + "/.git") {
                found = true
                break
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        for folder in asked { known[folder] = found }
        return found
    }
}
