import Foundation
import Testing
@testable import OriCode

/// Which files a turn made, as the card at the end of its reply lists them (TurnFiles).
struct TurnFilesTests {
    @Test func namesPathsHoweverTheyAreWritten() {
        let said = """
        python export.py --out "out/Let It Cook - Report.pdf" && cp a.png b.PNG
        Saved to `~/Desktop/summary.docx`, see [the notes](notes.md) and Let\\ It\\ Cook.pptx.
        Open file:///Users/me/plan.key or **chart.svg**. Not this: model.ckpt, x.pdfx
        """
        #expect(TurnFiles.named(in: said) == [
            "out/Let It Cook - Report.pdf", "a.png", "b.PNG", "~/Desktop/summary.docx", "notes.md", "Let It Cook.pptx",
            "///Users/me/plan.key", "chart.svg",
        ])
    }

    @Test func listsWhatTheTurnWroteOfAnOpenedKind() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "turnfiles-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo", loose = root + "/loose"
        let before = Date.now.addingTimeInterval(-3600)
        for folder in [repo + "/.git", repo + "/node_modules", repo + "/.cache", loose] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for file in ["report.pdf", "notes.md", "old.pdf", "make.py", "node_modules/x.pdf", ".cache/y.png"] {
            FileManager.default.createFile(atPath: repo + "/" + file, contents: Data("x".utf8))
        }
        for file in ["summary.md", "data.csv"] {
            FileManager.default.createFile(atPath: loose + "/" + file, contents: Data("x".utf8))
        }
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: repo + "/old.pdf")

        let said = ["Wrote report.pdf, notes.md, make.py, old.pdf, missing.pdf, node_modules/x.pdf and .cache/y.png.",
                    "Also \(loose)/summary.md and \(loose)/data.csv, and report.pdf again."]
        let made = TurnFiles.made(paths: [], said: said, cwd: repo, since: .now.addingTimeInterval(-60), temporary: [])
        let real = (root as NSString).resolvingSymlinksInPath
        // In the repository only the PDF counts: its Markdown is a change, its script is code, the
        // old PDF was there before the turn, and the rest are a dependency's or hidden.
        #expect(made.map(\.path) == [real + "/repo/report.pdf", real + "/loose/summary.md", real + "/loose/data.csv"])
        #expect(made.first?.kind.isEmpty == false)
    }

    @Test func leavesTemporaryFilesOut() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "turnfiles-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder + "/shot.png", contents: Data("x".utf8))
        #expect(TurnFiles.made(paths: [folder + "/shot.png"], said: [], cwd: folder, since: .distantPast).isEmpty)
    }
}
