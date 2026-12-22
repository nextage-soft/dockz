import SwiftUI

/// The Cloudflare part of the Sharing card: on or off, which ports (only
/// those that speak HTTP, the only kind a public hostname carries), and
/// each public URL. Signed in, the user can change its name. Quick
/// addresses are random, so they have none to change.
struct CloudflareSharingSection: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var cloudflare: CloudflareState
    let container: ContainerSummary
    @State private var editing: [Int: String] = [:]
    @State private var renameError: String?

    private var id: String { CloudflareExtension.id }

    var body: some View {
        if let share = ExtensionCatalog.cloudflared.share {
            ExtensionShareToggle(extensions: extensions, container: container, extensionID: id, share: share)
                .onAppear { if extensions.setupNeeded(id) == nil { extensions.probeWebPorts(container) } }
        }
        if extensions.isJoined(container, to: id), CloudflareExtension.mode(extensions.config.settings[id]) != nil {
            let web = cloudflare.webPorts(of: container.id)
            JoinPortsPicker(extensions: extensions, container: container, extensionID: id,
                            offered: web, defaultPorts: Array(web.prefix(1)))
            if web.isEmpty && extensions.joinedPorts(container, extensionID: id) == nil {
                Text(container.isRunning ? "No port of this container answers HTTP. Add the port the web app listens on."
                     : "Public again when it runs.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            urls
        }
    }

    @ViewBuilder
    private var urls: some View {
        let account = CloudflareExtension.Account(settings: extensions.config.settings[id])
        let routes = extensions.config.publicRoutes[id]?[ExtensionJoinModel.key(for: container)] ?? [:]
        let live = Dictionary(extensions.publicURLs(container).map { ($0.container, $0.url) },
                              uniquingKeysWith: { first, _ in first })
        let served = extensions.joinedPorts(container, extensionID: id)
            ?? Array(cloudflare.webPorts(of: container.id).prefix(1))
        if let account {
            ForEach(routes.keys.compactMap(Int.init).filter(served.contains).sorted(), id: \.self) { port in
                named(port, routes: routes, zone: account.zone, live: live)
            }
        } else {
            ForEach(served.sorted(), id: \.self) { port in
                HStack(spacing: 6) {
                    Text("Port \(port)").font(.caption2).foregroundStyle(.secondary)
                    if let url = live[port] { PublicURLLink(url: url) } else { Text("Starting…").font(.caption2) }
                    Spacer()
                }
            }
        }
        if let renameError {
            Text(renameError).font(.caption2).foregroundStyle(.red)
        }
    }

    /// A signed-in port: its editable name on the domain, and the URL once applied.
    private func named(_ port: Int, routes: [String: PublicRoute], zone: String, live: [Int: String]) -> some View {
        HStack(spacing: 6) {
            TextField("name", text: Binding(get: { editing[port] ?? routes[String(port)]?.label ?? "" },
                                            set: { editing[port] = $0 }))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 160)
                .onSubmit { rename(port) }
            Text(".\(zone)  → \(port)").font(.caption2).foregroundStyle(.secondary)
            if let url = live[port] { PublicURLLink(url: url) } else { Text("Applying…").font(.caption2) }
            Spacer()
        }
    }

    private func rename(_ port: Int) {
        guard let label = editing[port] else { return }
        if extensions.setPublicLabel(label, container: container, port: port) {
            editing[port] = nil
            renameError = nil
        } else {
            renameError = "\"\(label)\" cannot be used: letters, digits and dashes only, and not a name another container has."
        }
    }
}
