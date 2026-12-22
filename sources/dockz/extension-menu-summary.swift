import SwiftUI

/// What the menu bar says about extensions: how many containers can be
/// reached from outside this Mac right now, and new versions. It counts what
/// is served, not what was chosen: a joined container that is stopped is
/// not shared.
struct ExtensionMenuSummary: Equatable {
    var inTailnet = 0
    var isPublic = 0
    /// "Tailscale 1.108.0", one per extension with a newer version.
    var updates: [String] = []

    var sharedTitle: String? {
        var parts: [String] = []
        if inTailnet > 0 { parts.append("\(inTailnet) in tailnet") }
        if isPublic > 0 { parts.append("\(isPublic) public") }
        return parts.isEmpty ? nil : "Shared: " + parts.joined(separator: ", ")
    }

    var updateTitles: [String] { updates.map { "Update to \($0)…" } }
}

extension ExtensionStore {
    var menuSummary: ExtensionMenuSummary {
        var summary = ExtensionMenuSummary()
        if vmReachable {
            let running = localContainers.filter(\.isRunning)
            summary.inTailnet = running.filter { !tailnetPorts($0).isEmpty }.count
            summary.isPublic = running.filter { !publicURLs($0).isEmpty }.count
        }
        summary.updates = ExtensionCatalog.all.compactMap { definition in
            availableUpdate(definition.id).map { "\(definition.name) \($0)" }
        }
        return summary
    }
}

/// The dot on Extensions in the sidebar while there is a newer version. Its
/// own view, because the sidebar does not observe the extension store.
struct ExtensionUpdateDot: View {
    @ObservedObject var extensions: ExtensionStore

    var body: some View {
        if ExtensionCatalog.all.contains(where: { extensions.availableUpdate($0.id) != nil }) {
            Circle().fill(.red).frame(width: 6, height: 6).offset(x: 2, y: -2)
                .accessibilityLabel("Update available")
        }
    }
}
