import SwiftUI

/// Extensions page: one card per extension in the catalog. Nothing is
/// installed until the user turns it on, and removing it deletes every file
/// it put in the VM. Extensions run as hidden services in the Docker VM, so
/// they never appear among containers.
struct ExtensionsListView: View {
    @ObservedObject var store: DashboardStore
    @ObservedObject var extensions: ExtensionStore
    @State private var pendingRemoval: ExtensionDefinition?

    init(store: DashboardStore) {
        self.store = store
        self.extensions = store.extensions
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Run in the DockZ VM, downloaded only when you turn one on")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Update automatically", isOn: Binding(get: { extensions.config.autoUpdate },
                                                             set: { extensions.setAutoUpdate($0) }))
                    .toggleStyle(.checkbox)
                    .font(.callout)
                    .help("Install new versions when they come out. Your setup is kept, sharing stops for a few seconds.")
                Button {
                    extensions.refresh()
                    extensions.updateChecker.check(force: true)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Ask the VM again, and look for new versions")
                .disabled(!extensions.vmReachable)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    if !extensions.vmReachable {
                        HStack {
                            Label("Extensions run in the Docker VM: \(store.localEngine.label.lowercased()).",
                                  systemImage: "exclamationmark.circle")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if store.localEngine.canStart {
                                Button("Start VM") { store.hostActions?.startVM() }
                            }
                        }
                    }
                    ForEach(ExtensionCatalog.all) { definition in
                        if extensions.vmReachable { card(definition) } else { offlineCard(definition) }
                    }
                }
                .padding(14)
            }
        }
        .onAppear { extensions.refresh() }
        .confirmationDialog(
            "Remove \(pendingRemoval?.name ?? "")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove and delete its files from the VM", role: .destructive) {
                if let definition = pendingRemoval { extensions.remove(definition.id) }
                pendingRemoval = nil
            }
        } message: {
            Text("Its programs, sign-in and settings in the VM are deleted. You can install it again later.")
        }
    }

    /// With the VM down only what the Mac remembers is true: no state, no
    /// addresses, and nothing to press.
    private func offlineCard(_ definition: ExtensionDefinition) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: definition.symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 5) {
                Text(definition.name).font(.system(.body, weight: .semibold))
                Text(definition.summary).font(.callout).foregroundStyle(.secondary)
                Text(extensions.config.installed[definition.id].map { "Version \($0.version) installed" } ?? "Not installed")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    private func card(_ definition: ExtensionDefinition) -> some View {
        let phase = extensions.phase(definition.id)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: definition.symbol)
                .font(.title2)
                .foregroundStyle(.blue.opacity(0.8))
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(definition.name).font(.system(.body, weight: .semibold))
                    badge(phase, definition)
                }
                Text(definition.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                detail(definition, phase)
                if let notice = extensions.notices[definition.id], !phase.isWorking {
                    Text(notice).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                if definition.id == TailscaleExtension.id, case .installed(let status) = phase,
                   status.service == .running {
                    TailscaleCardSection(extensions: extensions, tailscale: extensions.tailscale)
                }
                if definition.id == CloudflareExtension.id, case .installed = phase {
                    CloudflareCardSection(extensions: extensions, cloudflare: extensions.cloudflare)
                }
            }
            Spacer(minLength: 8)
            actions(definition, phase)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private func badge(_ phase: ExtensionStore.Phase, _ definition: ExtensionDefinition) -> some View {
        switch phase {
        case .installed(let status):
            switch status.service {
            case .running: pill("Running", .green)
            case .stopped: pill("Stopped", .orange)
            // Quick tunnels run as their own processes: the named service
            // waiting for a token is expected then, not "not set up".
            case .waiting where CloudflareExtension.mode(extensions.config.settings[definition.id]) == .quick:
                pill("Quick tunnels", .green)
            case .waiting: pill("Not set up", .secondary)
            case .none: pill("Installed", .secondary)
            }
        case .missing: pill("Missing from the VM", .orange)
        case .working, .unknown: ProgressView().controlSize(.small)
        case .notInstalled: EmptyView()
        }
    }

    private func pill(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func detail(_ definition: ExtensionDefinition, _ phase: ExtensionStore.Phase) -> some View {
        switch phase {
        case .installed(let status):
            Text("Version \(status.version ?? "?") · uses \(Self.size(kilobytes: status.kilobytes)) in the VM")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let previous = status.previous {
                Text("Version \(previous) is kept for a day, or until the VM restarts, to go back to.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if definition.service == nil {
                Text("Nothing runs until you share a container through it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .missing(let version):
            Text("Version \(version) was installed, but the VM no longer has it (its disk was rebuilt). Reinstall to bring it back.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .working(let step):
            Text(step).font(.caption).foregroundStyle(.secondary)
        case .unknown:
            Text("Asking the VM…").font(.caption).foregroundStyle(.secondary)
        case .notInstalled:
            EmptyView()
        }
    }

    @ViewBuilder
    private func actions(_ definition: ExtensionDefinition, _ phase: ExtensionStore.Phase) -> some View {
        switch phase {
        case .installed(let status):
            VStack(alignment: .trailing, spacing: 6) {
                if let version = extensions.availableUpdate(definition.id) {
                    Button("Update to \(version)") { extensions.install(definition.id) }
                        .buttonStyle(.borderedProminent)
                        .disabled(extensions.isBusy(definition.id))
                        .help("Your setup is kept. Containers shared through \(definition.name) cannot be reached for a few seconds.")
                }
                if status.service == .stopped, extensions.availableUpdate(definition.id) == nil {
                    Button("Reinstall") { extensions.install(definition.id) }
                }
                Button("Remove…") { pendingRemoval = definition }
            }
        case .missing:
            HStack {
                Button("Reinstall") { extensions.install(definition.id) }
                    .buttonStyle(.borderedProminent)
                Button("Remove…") { pendingRemoval = definition }
            }
        case .notInstalled:
            Button("Install") { extensions.install(definition.id) }
                .help("Downloads the latest release from its publisher")
        case .working, .unknown:
            EmptyView()
        }
    }

    static func size(kilobytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(kilobytes) * 1024, countStyle: .file)
    }
}
