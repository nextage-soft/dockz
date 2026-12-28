import AppKit
import SwiftUI

/// Share controls of a container, one set per extension: the button in its
/// row, the button with its addresses, and the head of its section on the
/// Sharing card. Shown for the local engine only. An extension that is not
/// installed or set up has its button too: a click says what is missing and
/// leads to the Extensions page.

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// The icon in a container row: click to share, or to stop.
struct ExtensionShareButton: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var tailscale: TailscaleController
    @ObservedObject var cloudflare: CloudflareState
    let container: ContainerSummary
    let extensionID: String
    let share: ExtensionShareSpec

    var body: some View {
        let state = extensions.shareState(container, extensionID: extensionID)
        let byLabel = extensions.isJoinedByLabel(container, extensionID: extensionID)
        let pending = extensions.isJoinPending(container, extensionID: extensionID)
        let on = state == .shared || state == .waiting
        Button {
            guard !ExtensionStore.isRepeatClick else { return }
            extensions.requestJoined(!on, container: container, extensionID: extensionID)
        } label: {
            Image(systemName: on ? share.sharedSymbol : share.symbol)
                .foregroundStyle(state == .shared ? Color.blue : state == .waiting ? .orange : .secondary)
                .opacity(state == .notSetUp ? 0.6 : 1)
        }
        .disabled(byLabel || pending)
        .help(pending ? "Applying…" : help(state, byLabel: byLabel))
        .accessibilityLabel(on ? share.shared : share.offer)
    }

    private func help(_ state: ShareState, byLabel: Bool) -> String {
        if byLabel { return "\(share.shared) by its label \(ExtensionJoinModel.label(for: extensionID))=join" }
        let needed = extensions.setupNeeded(extensionID)
        switch state {
        case .notSetUp: return "\(share.offer). \(needed?.title ?? "")"
        case .off: return share.offer
        case .shared: return "\(share.shared). Click to stop"
        case .waiting: return "On, not reachable yet. \(needed.map { "\($0.title). " } ?? "")Click to stop"
        }
    }
}

/// Where a container answers: its ports on this Mac, then one button per
/// extension that serves it, to copy or open those addresses.
struct ContainerAddressButtons: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var tailscale: TailscaleController
    @ObservedObject var cloudflare: CloudflareState
    let container: ContainerSummary
    let problems: [PortProblem]

    var body: some View {
        let shared = ExtensionCatalog.all.compactMap { definition -> SharedBy? in
            let links = extensions.shareLinks(container, extensionID: definition.id)
            guard let share = definition.share, !links.isEmpty else { return nil }
            return SharedBy(id: definition.id, share: share, links: links)
        }
        // No empty HStack: it would still get its parent's spacing.
        if !container.publicTCPPorts.isEmpty || !shared.isEmpty
            || problems.contains(where: { $0.isUDP && container.publicUDPPorts.contains($0.port) }) {
            HStack(spacing: 6) {
                LocalPortBadges(container: container, problems: problems)
                ForEach(shared) { entry in linkButton(entry.share, entry.links) }
            }
        }
    }

    private struct SharedBy: Identifiable {
        let id: String
        let share: ExtensionShareSpec
        let links: [ShareLink]
    }

    private func linkButton(_ share: ExtensionShareSpec, _ links: [ShareLink]) -> some View {
        let color: Color = share.reach == .internet ? .orange : .purple
        return Menu {
            ForEach(links) { link in
                Button("Copy \(link.address)") { copyToPasteboard(link.address) }
                Button("Open in Browser") { if let url = link.url { NSWorkspace.shared.open(url) } }
                if link != links.last { Divider() }
            }
        } label: {
            Label(share.linkTitle, systemImage: "link")
                .font(.caption2.weight(.medium))
                .foregroundStyle(color)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.14)))
        .help(links.map(\.address).joined(separator: "\n"))
    }
}

/// The switch of one extension on the Sharing card, and what is missing
/// before it can be turned on.
struct ExtensionShareToggle: View {
    @ObservedObject var extensions: ExtensionStore
    let container: ContainerSummary
    let extensionID: String
    let share: ExtensionShareSpec

    var body: some View {
        let byLabel = extensions.isJoinedByLabel(container, extensionID: extensionID)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { extensions.isJoined(container, to: extensionID) },
                set: { extensions.requestJoined($0, container: container, extensionID: extensionID) }
            )) {
                Text(share.toggle).font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(byLabel || extensions.isJoinPending(container, extensionID: extensionID))
            if byLabel {
                Text("On by the label \(ExtensionJoinModel.label(for: extensionID))=join in its compose file.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let needed = extensions.setupNeeded(extensionID) {
                HStack(spacing: 8) {
                    Text("\(needed.title).").font(.caption2).foregroundStyle(.secondary)
                    Button("Open Extensions") { extensions.showExtensionsPage() }.controlSize(.small)
                }
            }
        }
    }
}

/// Sharing card on the container page: one section per extension.
struct ContainerSharingCard: View {
    @ObservedObject var extensions: ExtensionStore
    let container: ContainerSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sharing").font(.callout.weight(.semibold))
            TailscaleSharingSection(extensions: extensions, tailscale: extensions.tailscale, container: container)
            Divider()
            CloudflareSharingSection(extensions: extensions, cloudflare: extensions.cloudflare, container: container)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

/// Shows `sharePrompt` over the window. A modifier of its own, because the
/// window does not observe the extension store.
struct SharePromptAlert: ViewModifier {
    @ObservedObject var extensions: ExtensionStore

    func body(content: Content) -> some View {
        content.alert(
            extensions.sharePrompt?.title ?? "",
            isPresented: Binding(get: { extensions.sharePrompt != nil },
                                 set: { if !$0 { extensions.sharePrompt = nil } }),
            presenting: extensions.sharePrompt
        ) { prompt in
            Button(prompt.action, role: prompt.kind == .bothWays ? .destructive : nil) {
                // After this alert is gone: going on may show another.
                DispatchQueue.main.async { extensions.acceptSharePrompt(prompt) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
    }
}
