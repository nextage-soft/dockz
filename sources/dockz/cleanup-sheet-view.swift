import SwiftUI

/// "Clean Up" panel: pick what to remove (old images, build cache, …), read
/// the list, run it, and see how much came back. Removing frees space inside
/// the VM. The store follows up with a disk reclaim so the bytes return to
/// the Mac too.
struct CleanupSheetView: View {
    @ObservedObject var store: DashboardStore
    @Environment(\.dismiss) private var dismiss
    // Volumes hold user data and stopped containers may be started again, so
    // those are off until asked for.
    @State private var kinds: Set<RemovalPlan.Kind> = [.images, .buildCache]

    var body: some View {
        Group {
            if let plan = store.removalPlan {
                RemovalPreviewView(plan: plan, place: store.targetSuffix,
                                   onCancel: { store.removalPlan = nil },
                                   onConfirm: { store.confirmRemoval(reclaim: true) })
            } else {
                options
            }
        }
        .noticeBanner(store)
        .onDisappear { store.removalPlan = nil }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "paintbrush")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Clean Up").font(.headline)
                    Text("Removes unused docker data, then returns the space to your Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Unused images (not used by any container)", isOn: isOn(.images))
                    Toggle("Build cache", isOn: isOn(.buildCache))
                    Toggle("Stopped containers", isOn: isOn(.containers))
                    Toggle("Unused networks", isOn: isOn(.networks))
                    Toggle(isOn: isOn(.volumes)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Unused volumes without a name")
                            Text("Deletes their data — cannot be undone.")
                                .font(.caption2).foregroundStyle(.red)
                        }
                    }
                }
                .padding(6)
            }

            if !store.cleanupResult.isEmpty {
                Text(store.cleanupResult)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !store.reclaimResult.isEmpty && !store.removalBusy {
                Text(store.reclaimResult)
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Button("Close") { dismiss() }
                Spacer()
                if store.removalBusy || store.reclaimBusy {
                    ProgressView().controlSize(.small)
                    Text(store.removalBusy ? "Working…" : "Reclaiming…")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Review…") { store.planRemoval(kinds) }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.removalBusy || store.reclaimBusy || !store.engineReady || kinds.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 440)
    }

    private func isOn(_ kind: RemovalPlan.Kind) -> Binding<Bool> {
        Binding(get: { kinds.contains(kind) },
                set: { if $0 { kinds.insert(kind) } else { kinds.remove(kind) } })
    }
}
