import SwiftUI

/// The list of what a bulk removal deletes, and the only button that does it.
struct RemovalPreviewView: View {
    let plan: RemovalPlan
    let place: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.items.isEmpty ? "Nothing to remove\(place)" : "Remove these\(place)?").font(.headline)
            if !plan.items.isEmpty {
                List {
                    ForEach(plan.kinds, id: \.self) { kind in
                        Section("\(kind.title) (\(plan.items(of: kind).count))") {
                            ForEach(plan.items(of: kind)) { item in
                                HStack {
                                    Text(item.title).lineLimit(1).truncationMode(.middle).help(item.title)
                                    Spacer()
                                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .frame(height: 260)
            }
            ForEach(plan.notes, id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(4).help(note)
            }
            if plan.deletesData {
                Text("Data in these containers and volumes is deleted and cannot be brought back.")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                // Return must not delete anything.
                Button(plan.items.isEmpty ? "Close" : "Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                if !plan.items.isEmpty {
                    Button("Remove \(plan.items.count) \(plan.items.count == 1 ? "item" : "items")",
                           role: .destructive, action: onConfirm)
                }
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

extension View {
    /// Shows the store's removal plan over a list page.
    func removalPreview(_ store: DashboardStore) -> some View {
        sheet(item: Binding(get: { store.removalPlan }, set: { if $0 == nil { store.removalPlan = nil } })) { plan in
            RemovalPreviewView(plan: plan, place: store.targetSuffix,
                               onCancel: { store.removalPlan = nil },
                               onConfirm: { store.confirmRemoval(reclaim: false) })
        }
    }
}
