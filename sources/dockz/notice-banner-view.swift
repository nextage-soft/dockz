import SwiftUI

/// A failed operation, said at the bottom of the window without blocking it.
/// Goes by itself, but not while it is being read or lies behind a sheet.
/// What concerns the whole VM is an alert instead (DashboardStore.engineAlert).
private struct NoticeBanner: ViewModifier {
    @ObservedObject var store: DashboardStore
    /// The window's own banner waits while a sheet covers it.
    let waitsForSheets: Bool
    @State private var hovering = false

    static let visibleSeconds = 8.0

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let text = store.lastError { banner(text) }
            }
            .task(id: store.lastError) {
                guard store.lastError != nil else { return }
                var left = Self.visibleSeconds
                while left > 0 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if Task.isCancelled { return }
                    let covered = waitsForSheets && NSApp.windows.contains { $0.attachedSheet != nil }
                    if !hovering && !covered { left -= 0.25 }
                }
                store.lastError = nil
            }
    }

    private func banner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .lineLimit(6)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button { copyToPasteboard(text) } label: { Image(systemName: "doc.on.doc") }
                .help("Copy").accessibilityLabel("Copy message")
            Button { store.lastError = nil } label: { Image(systemName: "xmark") }
                .help("Dismiss").accessibilityLabel("Dismiss message")
        }
        .buttonStyle(.borderless)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.5)))
        .shadow(radius: 6, y: 2)
        .frame(maxWidth: 560)
        .padding(16)
        .onHover { hovering = $0 }
        .onDisappear { hovering = false }
    }
}

extension View {
    /// Shows failed operations over this view. A sheet that starts operations
    /// needs its own: the window's banner is behind it.
    func noticeBanner(_ store: DashboardStore, waitsForSheets: Bool = false) -> some View {
        modifier(NoticeBanner(store: store, waitsForSheets: waitsForSheets))
    }
}
