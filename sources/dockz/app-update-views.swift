import SwiftUI

/// Next to the version in the window's header, only while there is a newer one.
struct AppUpdateBadge: View {
    @ObservedObject var updates: AppUpdateStore

    var body: some View {
        if let progress = updates.progress {
            label("Updating \(Int(progress * 100))%")
        } else if let version = updates.offered {
            Button { updates.update() } label: { label("Update to \(version)") }
                .buttonStyle(.plain)
                .help(updates.canInstall ? "Install DockZ \(version) and restart DockZ" : "Open the release page of DockZ \(version)")
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium).monospacedDigit())
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            .foregroundStyle(Color.accentColor)
    }
}

/// Settings → About.
struct AppUpdateSettingRow: View {
    @ObservedObject var updates: AppUpdateStore

    var body: some View {
        Toggle("Tell me about new versions of DockZ",
               isOn: Binding(get: { updates.enabled }, set: { updates.setEnabled($0) }))
        HStack {
            Text(status).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let progress = updates.progress {
                ProgressView(value: progress).frame(width: 120)
            } else {
                if updates.checking { ProgressView().controlSize(.small) }
                if updates.available != nil {
                    Button("Release Page") { updates.openReleasePage() }
                    if updates.canInstall { Button("Update & Restart…") { updates.update() } }
                }
                Button("Check Now") { updates.checkNow() }.disabled(updates.checking)
            }
        }
    }

    private var status: String {
        if updates.progress != nil { return "Downloading the new version. DockZ restarts when it is ready." }
        return updates.message ?? updates.available.map { "DockZ \($0) is available." }
            ?? "Asks GitHub when DockZ opens and once a day. Nothing is installed without you."
    }
}
