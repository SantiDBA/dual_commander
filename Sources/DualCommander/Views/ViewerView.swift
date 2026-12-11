import AppKit
import SwiftUI

/// A file the user asked to view with F3. Windows reference it by `id`.
struct ViewerRequest: Identifiable {
    let id = UUID()
    let provider: any FileSystemProvider
    let path: String
    let name: String
    let size: Int64
}

/// F3 read-only viewer: text (auto-detected encoding) or hex, with the system find bar (⌘F).
struct ViewerView: View {
    let requestID: UUID?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable { case text = "Text", hex = "Hex" }
    private struct Loaded {
        var data: Data
        var truncated: Bool
        var content: FileContent
    }

    @State private var loaded: Loaded?
    @State private var error: String?
    @State private var mode: Mode = .text
    @State private var wrap = true
    @State private var hexText: String?

    private var request: ViewerRequest? { requestID.flatMap { model.viewers[$0] } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(request?.name ?? String(localized: "Viewer"))
        .task(id: requestID) {
            // A window restored from a previous launch has no request behind it.
            guard request != nil else { dismiss(); return }
            await load()
        }
        .onDisappear { if let requestID { model.viewers[requestID] = nil } }
        .background {
            // Esc closes the viewer, like F3/Esc in Norton Commander.
            Button("") { dismiss() }.keyboardShortcut(.cancelAction).hidden()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker("", selection: $mode) {
                Text("Text").tag(Mode.text)
                Text("Hex").tag(Mode.hex)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
            .disabled(loaded == nil)
            Toggle("Wrap", isOn: $wrap).toggleStyle(.checkbox).disabled(mode == .hex)
            Spacer()
            Text(info).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var content: some View {
        if request == nil {
            placeholder(String(localized: "This file is no longer open."))
        } else if let error {
            placeholder(error)
        } else if let loaded {
            switch (mode, loaded.content) {
            case (.text, .text(let s, _)):
                ReadOnlyTextView(text: s, wrap: wrap)
            case (.text, .binary):
                placeholder(String(localized: "Binary file — switch to Hex to see its bytes."))
            case (.hex, _):
                if let hexText { ReadOnlyTextView(text: hexText, wrap: false) }
                else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task { await renderHex(loaded.data) } }
            }
        } else {
            ProgressView("Reading…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var info: String {
        guard let request else { return "" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        var parts = [request.path, f.string(fromByteCount: request.size)]
        if let loaded {
            switch loaded.content {
            case .text(_, let enc): parts.append(Self.encodingName(enc))
            case .binary: parts.append(String(localized: "binary"))
            }
            if mode == .hex, loaded.data.count > FileDocumentLoader.hexLimit {
                parts.append(String(localized: "hex shows first \(f.string(fromByteCount: Int64(FileDocumentLoader.hexLimit)))"))
            } else if loaded.truncated {
                parts.append(String(localized: "showing first \(f.string(fromByteCount: Int64(loaded.data.count)))"))
            }
        }
        return parts.joined(separator: " · ")
    }

    static func encodingName(_ e: String.Encoding) -> String {
        switch e {
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        case .isoLatin1: "ISO Latin-1"
        default: e.description
        }
    }

    private func load() async {
        guard let request, loaded == nil else { return }
        do {
            let r = try await request.provider.readPrefix(request.path, maxBytes: FileDocumentLoader.viewerLimit)
            let content = await Task.detached { FileDocumentLoader.classify(r.data, truncated: r.truncated) }.value
            loaded = Loaded(data: r.data, truncated: r.truncated, content: content)
            if case .binary = content { mode = .hex }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func renderHex(_ data: Data) async {
        hexText = await Task.detached { FileDocumentLoader.hexDump(data) }.value
    }
}

/// Read-only, selectable, monospaced NSTextView with the find bar enabled.
/// Uses TextKit 1 with non-contiguous layout so multi-MB files scroll smoothly.
struct ReadOnlyTextView: NSViewRepresentable {
    let text: String
    let wrap: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let tv = NSTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.layoutManager?.allowsNonContiguousLayout = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = tv
        apply(to: scroll, textView: tv, coordinator: context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        apply(to: scroll, textView: tv, coordinator: context.coordinator)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var text: String?; var wrap: Bool? }

    private func apply(to scroll: NSScrollView, textView tv: NSTextView, coordinator c: Coordinator) {
        if c.text != text {
            tv.string = text
            tv.scrollToBeginningOfDocument(nil)
            c.text = text
        }
        guard c.wrap != wrap else { return }
        c.wrap = wrap
        applyWrap(wrap, scroll: scroll, textView: tv)
    }
}

/// Switches a scroll-view-hosted NSTextView between soft wrap and one line per line.
func applyWrap(_ wrap: Bool, scroll: NSScrollView, textView tv: NSTextView) {
    guard let container = tv.textContainer else { return }
    scroll.hasHorizontalScroller = !wrap
    tv.isHorizontallyResizable = !wrap
    container.widthTracksTextView = wrap
    if wrap {
        container.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        tv.frame.size.width = scroll.contentSize.width
    } else {
        container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    }
}
