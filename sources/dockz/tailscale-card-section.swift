import SwiftUI

/// The Tailscale card's own part on the Extensions page: sign-in state, and
/// every joined container with the address the team uses.
struct TailscaleCardSection: View {
    @ObservedObject var extensions: ExtensionStore
    @ObservedObject var tailscale: TailscaleController
    @State private var confirmSignOut = false
    @State private var loginServer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            signIn
            if let message = tailscale.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if tailscale.status?.isRunning == true { joined }
        }
        .padding(.top, 4)
        .onAppear {
            loginServer = extensions.config.settings[TailscaleExtension.id]?[TailscaleExtension.loginServerKey] ?? ""
            extensions.syncJoins()
        }
        .confirmationDialog("Sign out of Tailscale?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { tailscale.signOut() }
        } message: {
            Text("The VM leaves your tailnet and the addresses of shared containers stop working until you sign in again. Your choice of containers is kept.")
        }
    }

    @ViewBuilder
    private var signIn: some View {
        if tailscale.signingIn {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to finish signing in…").font(.caption)
                Button("Cancel") { tailscale.cancelSignIn() }.controlSize(.small)
            }
        } else if let status = tailscale.status, status.isRunning {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(signedInText(status)).font(.caption).textSelection(.enabled)
                Spacer()
                Button("Sign out…") { confirmSignOut = true }.controlSize(.small)
            }
        } else if tailscale.status == nil {
            Text("Starting Tailscale in the VM…").font(.caption).foregroundStyle(.secondary)
        } else if tailscale.status?.needsApproval == true {
            HStack(spacing: 8) {
                Text("Signed in. Waiting for your tailnet admin to approve this device.")
                    .font(.caption).foregroundStyle(.orange)
                Spacer()
                Button("Sign out…") { confirmSignOut = true }.controlSize(.small)
            }
        } else {
            HStack(spacing: 8) {
                Text("Sign in to put this VM on your tailnet. Then share containers one by one.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Sign in…") { startSignIn() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("Opens the sign-in page in your browser")
            }
            HStack(spacing: 6) {
                Text("Login server").font(.caption).foregroundStyle(.secondary)
                TextField("Tailscale (default), or your Headscale URL", text: $loginServer)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit(startSignIn)
            }
        }
    }

    /// Remembers the server (blank = Tailscale's own) and signs in with it.
    private func startSignIn() {
        guard extensions.allowChange() else { return }
        let server = loginServer.trimmingCharacters(in: .whitespaces)
        if server.isEmpty || TailscaleExtension.isValidLoginServer(server) {
            extensions.config.settings[TailscaleExtension.id, default: [:]][TailscaleExtension.loginServerKey] =
                server.isEmpty ? nil : server
            extensions.saveConfig()
        }
        tailscale.signIn(loginServer: server.isEmpty ? nil : server)
    }

    private func signedInText(_ status: TailscaleExtension.Status) -> String {
        var parts = [status.dnsName ?? "this VM"]
        if let tailnet = status.tailnet { parts.append("on \(tailnet)") }
        if let ip = status.ipv4 { parts.append("· \(ip)") }
        return parts.joined(separator: " ")
    }

    @ViewBuilder
    private var joined: some View {
        let containers = extensions.localContainers
            .filter { extensions.isJoined($0, to: TailscaleExtension.id) }
            .sorted { $0.name < $1.name }
        if containers.isEmpty {
            Text("No container is shared yet. Click the Tailscale icon on one in Containers, or use the Sharing card on its page.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Shared in your tailnet").font(.caption.weight(.semibold)).padding(.top, 4)
            ForEach(containers, id: \.id) { container in
                row(container)
            }
        }
    }

    private func row(_ container: ContainerSummary) -> some View {
        let served = extensions.tailnetPorts(container)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(container.name).font(.caption.weight(.medium))
                if !container.isRunning {
                    Text("stopped").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Stop sharing") {
                    extensions.setJoined(false, container: container, extensionID: TailscaleExtension.id)
                }
                .controlSize(.small)
                .disabled(extensions.isJoinedByLabel(container, extensionID: TailscaleExtension.id)
                          || extensions.isJoinPending(container, extensionID: TailscaleExtension.id))
            }
            ForEach(served, id: \.node) { entry in
                if let address = tailscale.status?.address(port: entry.node) {
                    HStack(spacing: 6) {
                        Text(address).font(.caption.monospaced()).textSelection(.enabled)
                        Text("→ \(entry.container)").font(.caption2).foregroundStyle(.secondary)
                        Button { copyToPasteboard(address) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless)
                            .help("Copy")
                    }
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.03)))
    }
}
