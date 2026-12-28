import SwiftUI

/// The ticked rows of a list. Only rows the user can see count: a row that
/// the filter hides, or that is gone, is never acted on.
struct ListSelection: Equatable {
    enum Mark { case none, some, all }

    private(set) var ids: Set<String> = []

    func contains(_ id: String) -> Bool { ids.contains(id) }

    func mark(of rows: [String]) -> Mark {
        let ticked = rows.filter(ids.contains).count
        return ticked == 0 ? .none : ticked == rows.count ? .all : .some
    }

    /// Ticks all of `rows`, or clears them when all are ticked already.
    mutating func toggle(_ rows: [String]) {
        if mark(of: rows) == .all { ids.subtract(rows) } else { ids.formUnion(rows) }
    }

    mutating func keep(only rows: [String]) { ids.formIntersection(rows) }
}

struct SelectionBox: View {
    @Binding var selection: ListSelection
    let rows: [String]
    let name: String

    var body: some View {
        let mark = selection.mark(of: rows)
        Button { selection.toggle(rows) } label: {
            Image(systemName: mark == .none ? "square" : mark == .all ? "checkmark.square.fill" : "minus.square.fill")
                .foregroundStyle(mark == .none ? Color.secondary : Color.accentColor)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Select \(name)")
        .accessibilityValue(mark == .none ? "off" : mark == .all ? "on" : "mixed")
    }
}

/// Under a list's header: tick everything shown, and what can be done with
/// the ticked rows.
struct SelectionBar<Actions: View>: View {
    @Binding var selection: ListSelection
    /// Ids of the rows shown now that can be ticked.
    let rows: [String]
    @ViewBuilder var actions: Actions

    var body: some View {
        let count = rows.filter(selection.contains).count
        HStack(spacing: 10) {
            SelectionBox(selection: $selection, rows: rows, name: "all")
            Text(count == 0 ? "Select all" : "\(count) selected").font(.caption).foregroundStyle(.secondary)
            if count > 0 { actions.controlSize(.small) }
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .disabled(rows.isEmpty)
        .onAppear { selection.keep(only: rows) }
        .onChange(of: rows) { selection.keep(only: $0) }
    }
}
