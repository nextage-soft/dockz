import SwiftUI

/// The Tailscale part of the container page, and the port picker every
/// extension uses. The controls they share are in extension-share-views.swift.

extension TailscaleExtension.Status {
    /// "dockz-mac.tail1234.ts.net:8080", or the 100.x address without MagicDNS.
    func address(port: Int) -> String? {
        guard let host = dnsName ?? ipv4 else { return nil }
        return "\(host):\(port)"
    }
}

/// The Tailscale part of the Sharing card on the container page.
struct TailscaleSharingSection: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var tailscale: TailscaleController
    let container: ContainerSummary

    private var id: String { TailscaleExtension.id }

    var body: some View {
        if let share = ExtensionCatalog.tailscale.share {
            ExtensionShareToggle(extensions: extensions, container: container, extensionID: id, share: share)
        }
        if extensions.isJoined(container, to: id) {
            JoinPortsPicker(extensions: extensions, container: container, extensionID: id,
                            offered: container.privateTCPPorts, defaultPorts: container.privateTCPPorts)
            if container.privateTCPPorts.isEmpty && extensions.joinedPorts(container, extensionID: id) == nil {
                Text("The image declares no ports. Add the port the app listens on.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            addresses
        }
    }

    @ViewBuilder
    private var addresses: some View {
        let served = extensions.tailnetPorts(container)
        if tailscale.status?.isRunning != true {
            // What the user has to do about it is said next to the switch.
            Text("Shared once Tailscale is connected.").font(.caption2).foregroundStyle(.orange)
        } else if !container.isRunning {
            Text("Shared again when it runs.").font(.caption2).foregroundStyle(.secondary)
        } else if served.isEmpty {
            Text("Applying…").font(.caption2).foregroundStyle(.secondary)
        }
        ForEach(served, id: \.node) { entry in
            if let address = tailscale.status?.address(port: entry.node) {
                HStack(spacing: 6) {
                    Text(address).font(.caption.monospaced()).textSelection(.enabled)
                    Text("→ \(entry.container)").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button { copyToPasteboard(address) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("Copy")
                }
            }
        }
    }
}

/// Ports with a checkbox each, plus a field for a port typed by hand.
/// `defaultPorts` are the ones served while the user has not picked any.
struct JoinPortsPicker: View {
    @ObservedObject var extensions: ExtensionStore
    let container: ContainerSummary
    let extensionID: String
    let offered: [Int]
    let defaultPorts: [Int]
    @State private var extraPort = ""

    var body: some View {
        let chosen = extensions.joinedPorts(container, extensionID: extensionID)
        let all = Array(Set(offered + (chosen ?? []))).sorted()
        HStack(spacing: 10) {
            Text("Ports").font(.caption).foregroundStyle(.secondary)
            ForEach(all, id: \.self) { port in
                Toggle(isOn: Binding(
                    get: { (chosen ?? defaultPorts).contains(port) },
                    set: { on in
                        var list = chosen ?? defaultPorts
                        if on { list.append(port) } else { list.removeAll { $0 == port } }
                        extensions.setJoinedPorts(list, container: container, extensionID: extensionID)
                    }
                )) { Text("\(port)").font(.caption.monospaced()) }
                .toggleStyle(.checkbox)
                .disabled(extensions.isJoinPending(container, extensionID: extensionID))
            }
            TextField("Add port", text: $extraPort)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 80)
                .onSubmit(addPort)
            Spacer()
        }
    }

    private func addPort() {
        guard let port = Int(extraPort.trimmingCharacters(in: .whitespaces)), (1...65535).contains(port) else { return }
        let list = (extensions.joinedPorts(container, extensionID: extensionID) ?? defaultPorts) + [port]
        extensions.setJoinedPorts(list, container: container, extensionID: extensionID)
        extraPort = ""
    }
}
