import SwiftUI

/// In the window's header while a VM is about to run out of something. It
/// stays until there is enough again: macOS may not let DockZ notify.
struct VMResourceBadge: View {
    @ObservedObject var watch: VMResourceWatch
    let open: (VMResourceWarning) -> Void

    var body: some View {
        if let first = watch.warnings.first {
            Button { open(first) } label: {
                Label(watch.warnings.count == 1 ? first.title : "\(first.title) (+\(watch.warnings.count - 1))",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(Color.orange)
            }
            .buttonStyle(.plain)
            .help(watch.warnings.map { "\($0.title). \($0.body)" }.joined(separator: "\n"))
        }
    }
}

extension VMResourceWarning {
    /// Where its limits, or the VM itself, can be changed.
    var section: DashboardRootView.Section { isDockerVM ? .settings : .machines }
}
