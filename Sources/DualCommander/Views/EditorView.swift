import AppKit
import SwiftUI

/// F4 quick editor: plain-text editing of a local or remote file, saved back (⌘S) in its
/// original encoding. Closing with unsaved changes asks first; a file changed on disk since
/// it was opened is only overwritten after confirmation.
struct EditorView: View {
    let documentID: UUID?
    @Environment(AppModel.self) private var model
    @State private var handle = EditorTextHandle()
    @State private var wrap = false
    @Environment(\.dismiss) private var dismiss

    private var doc: EditorDocument? { documentID.flatMap { model.editors[$0] } }

    var body: some View {
        VStack(spacing: 0) {
            if let doc {
                header(doc)
                Divider()
                content(doc)
            } else {
                placeholder(String(localized: "This file is no longer open."))
            }
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(doc?.name ?? String(localized: "Editor"))
        .task(id: documentID) {
            // A window restored from a previous launch has no document behind it.
            guard let doc else { dismiss(); return }
            if doc.state == .loading { await doc.load() }
        }
        .onDisappear { if let documentID { model.editors[documentID] = nil } }
        .background {
            WindowCloseGuard(isEdited: doc?.isDirty ?? false) { window in confirmClose(window) }
        }
    }

    private func header(_ doc: EditorDocument) -> some View {
        HStack(spacing: 10) {
            Button("Save") { Task { await save(doc) } }
                .keyboardShortcut("s")
                .disabled(doc.state != .ready || doc.isSaving || !doc.isDirty)
            Toggle("Wrap", isOn: $wrap).toggleStyle(.checkbox)
            Spacer()
            Text(info(doc)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder private func content(_ doc: EditorDocument) -> some View {
        switch doc.state {
        case .loading: ProgressView("Reading…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message): placeholder(message)
        case .ready: EditableTextView(text: doc.text, wrap: wrap, handle: handle) { doc.markEdited() }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func info(_ doc: EditorDocument) -> String {
        var parts = [doc.provider.isRemote ? "\(doc.provider.title):\(doc.path)" : doc.path]
        if doc.state == .ready { parts.append(doc.format.displayName) }
        if doc.isSaving { parts.append(String(localized: "Saving…")) } else if doc.isDirty { parts.append(String(localized: "Edited")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Saving

    /// Saves, asking before overwriting a file changed on disk. Returns true when saved.
    @discardableResult
    private func save(_ doc: EditorDocument) async -> Bool {
        let text = handle.string
        var result = await doc.save(text)
        if result == .changedOnDisk {
            let choice = await ask(
                String(localized: "“\(doc.name)” changed on disk since you opened it."),
                info: String(localized: "Overwriting replaces the other changes with yours."),
                buttons: [String(localized: "Cancel"), String(localized: "Overwrite")])   // Return must not overwrite
            guard choice == 1 else { return false }
            result = await doc.save(text, overwrite: true)
        }
        switch result {
        case .saved:
            model.fileSaved(doc)
            return true
        case .failed(let message):
            _ = await ask(String(localized: "Could not save “\(doc.name)”."), info: message, buttons: [String(localized: "OK")])
            return false
        case .changedOnDisk:
            return false
        }
    }

    private func confirmClose(_ window: NSWindow) -> Bool {
        guard let doc, doc.isDirty else { return true }
        Task {
            let choice = await ask(String(localized: "Save changes to “\(doc.name)”?"),
                                   info: String(localized: "Your changes are lost if you don't save them."),
                                   buttons: [String(localized: "Save"), String(localized: "Cancel"), String(localized: "Don't Save")])
            switch choice {
            case 0: if await save(doc) { window.close() }
            case 2: window.close()
            default: break
            }
        }
        return false
    }

    /// Shows an alert as a sheet on the editor window; returns the index of the button pressed.
    private func ask(_ message: String, info: String, buttons: [String]) async -> Int {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        for b in buttons { alert.addButton(withTitle: b) }
        let index = { (r: NSApplication.ModalResponse) in r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue }
        guard let window = handle.textView?.window else { return index(alert.runModal()) }
        return await withCheckedContinuation { cont in
            alert.beginSheetModal(for: window) { cont.resume(returning: index($0)) }
        }
    }
}

/// Lets the SwiftUI view read the live text without copying it on every keystroke.
final class EditorTextHandle {
    weak var textView: NSTextView?
    var string: String { textView?.string ?? "" }
}

/// Editable plain-text NSTextView: monospaced, undo, find & replace bar, no smart
/// quotes/dashes/autocorrect (they would silently change code and config files).
struct EditableTextView: NSViewRepresentable {
    let text: String
    let wrap: Bool
    let handle: EditorTextHandle
    let onEdit: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let tv = NSTextView(usingTextLayoutManager: false)
        tv.isEditable = true
        tv.isRichText = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.layoutManager?.allowsNonContiguousLayout = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.string = text
        tv.delegate = context.coordinator
        handle.textView = tv

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = tv
        context.coordinator.wrap = wrap
        applyWrap(wrap, scroll: scroll, textView: tv)
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onEdit = onEdit
        guard let tv = scroll.documentView as? NSTextView, context.coordinator.wrap != wrap else { return }
        context.coordinator.wrap = wrap
        applyWrap(wrap, scroll: scroll, textView: tv)
    }

    func makeCoordinator() -> Coordinator { Coordinator(onEdit: onEdit) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onEdit: () -> Void
        var wrap: Bool?
        init(onEdit: @escaping () -> Void) { self.onEdit = onEdit }
        func textDidChange(_ notification: Notification) { onEdit() }
    }
}

/// Hooks `windowShouldClose` of the hosting window (SwiftUI has no API for it) and mirrors
/// the dirty state into the close button's dot.
struct WindowCloseGuard: NSViewRepresentable {
    let isEdited: Bool
    let shouldClose: (NSWindow) -> Bool

    func makeNSView(context: Context) -> GuardView { GuardView() }

    func updateNSView(_ view: GuardView, context: Context) {
        view.proxy.shouldClose = shouldClose
        view.isEdited = isEdited
        view.install()
    }

    final class GuardView: NSView {
        let proxy = WindowDelegateProxy()
        var isEdited = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            install()
        }

        func install() {
            guard let window else { return }
            window.isDocumentEdited = isEdited
            // SwiftUI may replace the delegate; wrap whatever is current.
            if window.delegate !== proxy {
                proxy.original = window.delegate
                window.delegate = proxy
            }
        }
    }
}

/// Answers `windowShouldClose` and forwards every other delegate message to SwiftUI's delegate.
final class WindowDelegateProxy: NSObject, NSWindowDelegate {
    var original: NSWindowDelegate?
    var shouldClose: ((NSWindow) -> Bool)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard shouldClose?(sender) ?? true else { return false }
        return original?.windowShouldClose?(sender) ?? true
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original?.responds(to: aSelector) == true ? original : super.forwardingTarget(for: aSelector)
    }
}
