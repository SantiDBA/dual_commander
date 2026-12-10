import SwiftUI

/// The tabs of one side (FEAT-1). Shown only when the side has more than one tab.
struct TabBar: View {
    @Environment(AppModel.self) private var model
    let side: Side

    var body: some View {
        let tabs = model.tabs(side)
        let current = model.tabIndex(side)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { i, tab in
                    TabButton(tab: tab, isCurrent: i == current,
                              select: { model.selectTab(side: side, index: i) },
                              close: {
                                  model.selectTab(side: side, index: i)
                                  model.closeTab(side: side)
                              })
                }
                Button { Task { await model.newTab(side: side) } } label: {
                    Image(systemName: "plus").frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .help("New Tab (⌘T)")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
        }
        .background(.bar)
    }
}

private struct TabButton: View {
    let tab: PaneModel
    let isCurrent: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if tab.provider.isRemote {
                Image(systemName: "network").font(.caption2).foregroundStyle(.secondary)
            }
            Text(tab.tabTitle).lineLimit(1).truncationMode(.middle)
            Button(action: close) { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless)
                .opacity(hovering || isCurrent ? 1 : 0)
                .help("Close Tab (⌘W)")
        }
        .font(.callout)
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: 180)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(isCurrent ? Color.accentColor.opacity(0.18) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(tab.provider.isRemote ? "\(tab.provider.title): \(tab.path)" : tab.path)
    }
}
