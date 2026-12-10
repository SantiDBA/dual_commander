import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than a .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        SSHMasterRegistry.shared.terminateAll()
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
        }
        .defaultSize(width: 1200, height: 720)
        .commands {
            CommanderCommands(model: model)
            TextEditingCommands()   // Edit ▸ Find (⌘F) drives the viewer's find bar
            // Viewers open only via F3, so drop SwiftUI's "New Viewer Window". An empty File
            // menu is hidden along with its Close item, so provide Close (⌘W) explicitly.
            CommandGroup(replacing: .newItem) {
                Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut("w")
            }
        }

        WindowGroup("Viewer", id: "viewer", for: UUID.self) { $id in
            ViewerView(requestID: id)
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
            Button("Rename…") { model.requestRename() }
                .keyboardShortcut(.function(2), modifiers: [])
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
            Button("Toggle Hidden Files") { model.activePane.showHidden.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Button("Switch Pane") { model.switchPane() }
                .keyboardShortcut("\t", modifiers: .control)
            Divider()
            Button("Connect SFTP…") { model.connectSide = model.active }
                .keyboardShortcut("k", modifiers: .command)
        }
    }
}

extension KeyEquivalent {
    /// F1…F12 (NSF1FunctionKey = 0xF704).
    static func function(_ n: Int) -> KeyEquivalent {
        KeyEquivalent(Character(UnicodeScalar(0xF703 + n)!))
    }
}
