import AppKit
import SwiftUI

/// The Cloudflare Tunnel card's own part on the Extensions page: pick a mode
/// (sign in to an account, or Quick tunnels with no account), the tunnel's
/// state, and every public container with its URL.
struct CloudflareCardSection: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var cloudflare: CloudflareState
    @State private var confirmSignOut = false

    private var settings: [String: String]? { extensions.config.settings[CloudflareExtension.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let busy = cloudflare.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.caption)
                }
            } else if cloudflare.signingIn {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for you to finish signing in…").font(.caption)
                    Button("Cancel") { extensions.cancelCloudflareSignIn() }.controlSize(.small)
                }
            } else if let account = CloudflareExtension.Account(settings: settings) {
                connected(account)
            } else if CloudflareExtension.mode(settings) == .quick {
                quick
            } else {
                choose
            }
            if let message = cloudflare.message {
                Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            leftRecords
        }
        .padding(.top, 4)
        .onAppear { extensions.syncJoins() }
        .confirmationDialog("Sign out of Cloudflare?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { extensions.disconnectCloudflare() }
        } message: {
            Text("DockZ deletes its tunnel and the DNS records it made, so every public URL stops working. Your choice of containers is kept.")
        }
    }

    @ViewBuilder
    private var choose: some View {
        HStack(spacing: 8) {
            Text("Public addresses on your own domain, https://<name>.<domain>. Sign in and pick the domain in your browser.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Sign in with Cloudflare…") { extensions.signInToCloudflare() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Opens the Cloudflare sign-in page in your browser")
        }
        HStack(spacing: 8) {
            Text("No account: random https://….trycloudflare.com addresses that change on restart. For testing.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Use Quick tunnels") { extensions.useQuickTunnels() }.controlSize(.small)
        }
    }

    @ViewBuilder
    private func connected(_ account: CloudflareExtension.Account) -> some View {
        HStack(spacing: 8) {
            if let connections = cloudflare.readyConnections, connections > 0 {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Connected to \(account.zone) · \(connections) tunnel connections").font(.caption)
            } else {
                ProgressView().controlSize(.small)
                Text("Connected to \(account.zone). Starting the tunnel in the VM…").font(.caption)
            }
            Spacer()
            Button("Sign out…") { confirmSignOut = true }.controlSize(.small)
        }
        shared
        ForEach(cloudflare.routeErrors.sorted(by: { $0.key < $1.key }), id: \.key) { entry in
            Text(entry.value).font(.caption2).foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var quick: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.circle").foregroundStyle(.orange)
            Text("Quick tunnels: random addresses that change on restart, for testing").font(.caption)
            Spacer()
            Button("Stop using Quick tunnels") { extensions.disconnectCloudflare() }.controlSize(.small)
        }
        shared
    }

    /// Every public container, its URLs, and Stop.
    @ViewBuilder
    private var shared: some View {
        let shared = extensions.localContainers.filter { extensions.isJoined($0, to: CloudflareExtension.id) }
        if shared.isEmpty {
            Text("Nothing is public. Click the globe on a container to publish it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(shared, id: \.id) { container in
            HStack(spacing: 6) {
                Text(container.name).font(.caption.weight(.medium))
                let urls = extensions.publicURLs(container)
                ForEach(urls, id: \.url) { entry in PublicURLLink(url: entry.url) }
                if urls.isEmpty && container.isRunning {
                    Text("Starting…").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                if !extensions.isJoinedByLabel(container, extensionID: CloudflareExtension.id) {
                    Button("Stop") {
                        extensions.setJoined(false, container: container, extensionID: CloudflareExtension.id)
                    }
                    .controlSize(.small)
                    .disabled(extensions.isJoinPending(container, extensionID: CloudflareExtension.id))
                }
            }
        }
    }

    /// Records the sign-in could not delete: the user deletes them.
    @ViewBuilder
    private var leftRecords: some View {
        let left = CloudflareExtension.leftRecords(settings)
        if !left.isEmpty {
            HStack(spacing: 8) {
                Text("DNS records left at Cloudflare: \(left.joined(separator: ", ")). Delete them in the dashboard.")
                    .font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
                Spacer()
                Button("Done") { extensions.dismissLeftRecords() }
                    .controlSize(.small)
                    .help("Hide this once the records are deleted")
            }
        }
    }
}

/// A public URL with open and copy buttons.
struct PublicURLLink: View {
    let url: String

    var body: some View {
        HStack(spacing: 4) {
            Text(url).font(.caption.monospaced()).textSelection(.enabled)
            Button { if let link = URL(string: url) { NSWorkspace.shared.open(link) } } label: {
                Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.borderless)
            .help("Open")
            Button { copyToPasteboard(url) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy")
        }
    }
}
