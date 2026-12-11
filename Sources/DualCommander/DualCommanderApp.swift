import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the main window so quitting can check for unsaved editors.
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than a .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Leftover temp copies of a run that crashed or was killed.
        DispatchQueue.global(qos: .utility).async { TempFiles.shared.purgeStale() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let dirty = model?.dirtyEditors ?? []
        guard !dirty.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = dirty.count == 1
            ? "“\(dirty[0].name)” has unsaved changes."
            : "\(dirty.count) files have unsaved changes."
        alert.informativeText = "Quitting discards them."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.saveSession()
            model?.unmountOwnedSMB()
        }
        SSHMasterRegistry.shared.terminateAll()
        TempFiles.shared.removeOwned()
    }
}

@main
struct DualCommanderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Dual Commander", id: "main") {
            ContentView()
                .environment(model)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1200, height: 720)
        .commands {
            CommanderCommands(model: model)
            TextEditingCommands()   // Edit ▸ Find (⌘F) drives the viewer's find bar
            // Viewers and editors open only via F3/F4, so drop SwiftUI's "New … Window" items. An empty File
            // menu is hidden along with its Close item, so provide Close (⌘W) explicitly.
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { Task { await model.newTab(side: model.active) } }
                    .keyboardShortcut("t")
                // In the main window ⌘W closes the active pane's tab, and the window only
                // when that pane has a single tab left.
                Button("Close Tab or Window") {
                    let window = NSApp.keyWindow
                    let isMain = window?.identifier?.rawValue.hasPrefix("main") == true
                    if !(isMain && model.closeTabForShortcut()) { window?.performClose(nil) }
                }
                .keyboardShortcut("w")
                Divider()
                Button("Show Next Tab") { model.nextTab() }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                    .disabled(model.tabs(model.active).count < 2)
                Button("Show Previous Tab") { model.previousTab() }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                    .disabled(model.tabs(model.active).count < 2)
            }
        }

        WindowGroup("Viewer", id: "viewer", for: UUID.self) { $id in
            ViewerView(requestID: id)
                .environment(model)
        }
        .defaultSize(width: 900, height: 640)

        WindowGroup("Editor", id: "editor", for: UUID.self) { $id in
            EditorView(documentID: id)
                .environment(model)
        }
        .defaultSize(width: 900, height: 640)
    }
}

struct CommanderCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Commander") {
            Button("View") { if let id = model.requestView() { openWindow(id: "viewer", value: id) } }
                .keyboardShortcut(.function(3), modifiers: [])
            Button("Edit") { if let id = model.requestEdit() { openWindow(id: "editor", value: id) } }
                .keyboardShortcut(.function(4), modifiers: [])
            Button("Edit Externally") { model.editExternally() }
                .keyboardShortcut(.function(4), modifiers: .shift)
            Button("Quick Look") { model.toggleQuickLook() }
                .keyboardShortcut("y", modifiers: .command)
            Button("Copy Path") { model.copyPaths() }
                .keyboardShortcut("c", modifiers: [.command, .option])
            Button("Rename…") { model.requestRename() }
                .keyboardShortcut(.function(2), modifiers: [])
            Button("Multi-Rename…") { Task { await model.requestBulkRename() } }
                .keyboardShortcut(.function(2), modifiers: .shift)
            Button("Copy to Other Pane") { model.copySelection() }
                .keyboardShortcut(.function(5), modifiers: [])
            Button("Move to Other Pane") { model.moveSelection() }
                .keyboardShortcut(.function(6), modifiers: [])
            Button("New Folder…") { model.requestMkdir() }
                .keyboardShortcut(.function(7), modifiers: [])
            Button("Delete…") { model.requestDelete() }
                .keyboardShortcut(.function(8), modifiers: [])
            Divider()
            Button("Refresh") { Task { await model.activePane.reload() } }
                .keyboardShortcut("r", modifiers: .command)
            Button("Parent Folder") { Task { await model.activePane.goUp() } }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Back") { Task { await model.activePane.goBack() } }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!model.activePane.canGoBack)
            Button("Forward") { Task { await model.activePane.goForward() } }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!model.activePane.canGoForward)
            Button("Toggle Hidden Files") { model.activePane.showHidden.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Button("Go to Path…") { model.focusPath = model.active }
                .keyboardShortcut("l", modifiers: .command)
            Button("Filter…") { model.focusFilter = model.active }
                .keyboardShortcut("f", modifiers: .command)
            Button("Find Files…") { model.requestSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Get Info…") { model.requestInfo() }
                .keyboardShortcut("i", modifiers: .command)
            Button("Open in Terminal") { Task { await model.openTerminal() } }
                .keyboardShortcut("t", modifiers: [.command, .option])
            Button("Switch Pane") { model.switchPane() }
                .keyboardShortcut("\t", modifiers: .control)
            Divider()
            Button("Compare Folders") { model.compareFolders() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Synchronize Folders…") { model.requestSync() }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Divider()
            Button("Connect SFTP…") { model.connectSide = model.active }
                .keyboardShortcut("k", modifiers: .command)
            Button("Connect S3…") { model.beginConnectS3(side: model.active) }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Connect SMB…") { model.beginConnectSMB(side: model.active) }
                .keyboardShortcut("k", modifiers: [.command, .option])
            Button("Disconnect SMB Share") { model.requestDisconnectSMB(side: model.active) }
                .disabled(model.smbMount(containing: model.pane(model.active).path) == nil)
            Button("Bookmark This Folder") { model.addBookmark() }
                .keyboardShortcut("d", modifiers: .command)
        }
    }
}

extension KeyEquivalent {
    /// F1…F12 (NSF1FunctionKey = 0xF704).
    static func function(_ n: Int) -> KeyEquivalent {
        KeyEquivalent(Character(UnicodeScalar(0xF703 + n)!))
    }
}
