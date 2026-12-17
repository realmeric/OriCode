import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The files a turn made (TurnFiles), at the end of its reply: how many, then a row for each with
/// its icon, name and kind. A click on a row shows it in Quick Look, where the arrows go through
/// the rest; its menu, or a right click, opens it with another app, shows it in Finder, copies its
/// path or shares it.
struct FilesCard: View {
    let files: [TurnFiles.File]
    @State private var previewing: URL?

    var body: some View {
        let urls = files.map { URL(fileURLWithPath: $0.path) }
        VStack(alignment: .leading, spacing: 0) {
            Text(files.count == 1 ? "1 file" : "\(files.count) files")
                .font(Type.secondary)
                .foregroundStyle(Ink.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 4)
            ForEach(files, id: \.path) { file in
                FileRow(file: file) { previewing = URL(fileURLWithPath: file.path) }
            }
        }
        .padding(4)
        .background(Surface.card, in: .rect(cornerRadius: 14, style: .continuous))
        .quickLookPreview($previewing, in: urls)
    }
}

private struct FileRow: View {
    let file: TurnFiles.File
    let preview: () -> Void
    @State private var hovering = false

    var body: some View {
        let url = URL(fileURLWithPath: file.path)
        HStack(spacing: 10) {
            Button(action: preview) {
                HStack(spacing: 10) {
                    Image(nsImage: Self.icon(for: url.pathExtension))
                        .resizable()
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.deletingPathExtension().lastPathComponent)
                            .font(Type.body)
                            .foregroundStyle(Ink.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(file.kind)
                            .font(Type.secondary)
                            .foregroundStyle(Ink.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(Pressing())
            .help((file.path as NSString).abbreviatingWithTildeInPath)
            Menu {
                FileActions(url: url)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(MoreButtonStyle())
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(hovering ? Surface.hover : .clear, in: .rect(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
        .contextMenu { FileActions(url: url) }
    }

    /// The icon Finder gives the kind, read once a kind: by type, so no file is read for it.
    private static var icons: [String: NSImage] = [:]

    private static func icon(for kind: String) -> NSImage {
        if let icon = icons[kind] { return icon }
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: kind) ?? .data)
        icons[kind] = icon
        return icon
    }
}

/// What a file's menu does, the same in the "…" menu and on a right click.
private struct FileActions: View {
    let url: URL

    var body: some View {
        Menu("Open With") {
            let main = NSWorkspace.shared.urlForApplication(toOpen: url)
            ForEach(NSWorkspace.shared.urlsForApplications(toOpen: url), id: \.self) { app in
                let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
                Button(app == main ? "\(name) (default)" : name) {
                    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                }
            }
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        }
        ShareLink(item: url)
    }
}

/// A row's click, the row dimmed while it's held.
private struct Pressing: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// The "…" at a row's end: secondary ink, lit under the pointer as an icon button is.
private struct MoreButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MoreButton(configuration: configuration)
    }

    private struct MoreButton: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? Ink.primary : Ink.secondary)
                .frame(width: 26, height: 26)
                .background(hovering || configuration.isPressed ? Surface.hover : .clear, in: .circle)
                .contentShape(.circle)
                .onHover { hovering = $0 }
        }
    }
}
