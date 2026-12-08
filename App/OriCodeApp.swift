import SwiftData
import SwiftUI

@main
struct OriCodeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private let container = Store.container()
    @State private var model: AppModel
    @State private var updates = Updates()

    init() {
        // A write to an engine that just died must fail as an error, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        _model = State(initialValue: AppModel(container: container, usageKept: .standard))
#if PERF
        PerfBench.appModel = _model.wrappedValue
#endif
    }

    var body: some Scene {
        Window(Build.name, id: "main") {
            RootView()
                .environment(model)
                .environment(updates)
                .modelContainer(container)
                .task {
                    delegate.openFolder = { [model] url in
                        if !url.hasDirectoryPath, model.attach(fileAt: url) { return }
                        model.addProject(at: url)
                    }
                    delegate.deliverEarlyFolders()
                    delegate.runningCommands = { [model] in model.runningCommands }
                    delegate.endCommands = { [model] in model.endShells() }
                    delegate.markCutOffTurns = { [model] in model.markCutOffTurns() }
                    delegate.dismissSheets = { [model] in
                        model.askingMacAccess = false
                        model.cutOffAside = true
                    }
                    delegate.restoreSheets = { [model] in model.cutOffAside = false }
                    delegate.closePhone = { [model] in model.phone.closing(as: .closed) }
                    delegate.phonePushed = { [model] info in model.phone.pushed(info) }
                    updates.say = { [model] line in model.say(line) }
                    // SwiftUI gives the window's first focus to the thread list as it shows the
                    // window, after the composer has taken the keyboard, so it's handed back.
                    model.returnKeyboard()
                    // The test host opens this build's own store, whose threads booting would pick up
                    // and send; a test that needs the engine makes its own model.
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
#if !PERF
                    // Asked once, at the first launch that hasn't answered: a new install's, or an
                    // install's first since the update that brought it. The bench's window has no sheet.
                    if MacAccess.unanswered { model.askingMacAccess = true }
#endif
                    // Here and not in the model: a test's model has a store of its own, with
                    // none of this build's threads in it, and would drop every draft kept.
                    model.pruneDrafts()
                    await model.boot()
                }
                .frame(minWidth: 720, minHeight: 480)
                .containerBackground(for: .window) { BehindWindowGlass() }
                .preferredColorScheme(.dark)
        }
        .commands { OriCodeCommands(model: model, updates: updates, quit: { [delegate] in delegate.quit() }) }
        // A toolbar row, so the traffic lights sit where a toolbar window's do: in from the
        // corner, inside the drawer's first row, level with the sidebar button and the capsule.
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowBackgroundDragBehavior(.enabled)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect.size
            let size = CGSize(width: min(1180, visible.width - 80), height: min(760, visible.height - 80))
            return WindowPlacement(.center, size: size)
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
