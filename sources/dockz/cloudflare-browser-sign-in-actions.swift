import AppKit
import Foundation

/// Signing in to Cloudflare through the browser, like Tailscale's sign-in:
/// start `cloudflared tunnel login` in the VM, poll it, open the URL it
/// prints once, and when cert.pem appears make (or find again) this Mac's
/// tunnel in the signed-in account.
extension ExtensionStore {
    /// How long to wait for the user to finish signing in.
    static let cloudflareSignInTimeout: TimeInterval = 10 * 60
    /// A login that is not running this long after the start has ended (the
    /// pidfile is written by the process itself, a moment after the start).
    static let cloudflareSignInGrace: TimeInterval = 6

    func signInToCloudflare() {
        let state = cloudflare
        guard !state.signingIn, state.busy == nil, let connect = shellForChange() else { return }
        state.signingIn = true
        state.openedLoginURL = nil
        state.message = "Starting sign-in…"
        state.signInDeadline = Date().addingTimeInterval(Self.cloudflareSignInTimeout)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let output = Self.runShell(CloudflareExtension.loginScript, connect: connect)
            DispatchQueue.main.async {
                guard let self, state.signingIn else { return }
                guard output?.contains("\(CloudflareExtension.loginMarker)-STARTED") == true else {
                    self.stopCloudflareSignIn(message: "Could not start the sign-in in the VM.")
                    return
                }
                state.signInTimer?.invalidate()
                state.signInTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.pollCloudflareSignIn() }
                }
            }
        }
    }

    func cancelCloudflareSignIn() {
        stopCloudflareSignIn(message: nil, stopLogin: true)
    }

    func stopCloudflareSignIn(message: String?, stopLogin: Bool = false) {
        let state = cloudflare
        state.signInTimer?.invalidate()
        state.signInTimer = nil
        state.signingIn = false
        state.message = message
        guard stopLogin, let connect = shellProvider() else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = Self.runShell(CloudflareExtension.cancelLoginScript, connect: connect)
        }
    }

    private func pollCloudflareSignIn() {
        let state = cloudflare
        guard state.signingIn, !state.signInPolling else { return }
        let now = Date()
        if let deadline = state.signInDeadline, now > deadline {
            stopCloudflareSignIn(message: "Sign-in timed out. Try again.", stopLogin: true)
            return
        }
        guard let connect = shellProvider() else { return }
        let started = (state.signInDeadline ?? now).addingTimeInterval(-Self.cloudflareSignInTimeout)
        state.signInPolling = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let output = Self.runShell(CloudflareExtension.loginPollScript, connect: connect)
            DispatchQueue.main.async {
                state.signInPolling = false
                // No answer: the VM is busy or restarting, ask again next tick.
                guard let self, state.signingIn, let output else { return }
                let poll = CloudflareExtension.parseLoginPoll(output)
                if poll.certReady {
                    self.stopCloudflareSignIn(message: nil)
                    self.finishCloudflareSignIn()
                } else if !poll.running, Date().timeIntervalSince(started) > Self.cloudflareSignInGrace {
                    // A cert moved by a poll whose answer was lost is still
                    // there: finishing tells the two apart.
                    self.stopCloudflareSignIn(message: nil)
                    self.finishCloudflareSignIn(ifMissing: "The sign-in ended before it finished. Try again.")
                } else if let url = poll.url, url.absoluteString != state.openedLoginURL {
                    state.openedLoginURL = url.absoluteString
                    NSWorkspace.shared.open(url)
                    state.message = "Finish signing in in your browser, and pick the domain for public addresses."
                }
            }
        }
    }

    /// Runs one API step, its error naming the step.
    nonisolated static func cloudflareStep<T>(_ step: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as CloudflareAPIClient.APIError { throw error.during(step) }
    }

    /// Reads the new cert.pem, looks up its domain, and makes this Mac's
    /// tunnel ("dockz-<Mac name>") or finds it again. Only ids go to
    /// extensions.json. The cert's token stays in memory.
    private func finishCloudflareSignIn(ifMissing: String? = nil) {
        let id = CloudflareExtension.id
        let state = cloudflare
        guard let connect = shellProvider(), state.busy == nil else { return }
        state.busy = "Connecting to Cloudflare…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Host.current() can take seconds (it asks the network): off the main thread.
            let name = TailscaleExtension.hostname(forMacName: Host.current().localizedName ?? "mac")
            let read = Self.readCloudflareCert(connect: connect)
            let result = Result { () -> (CloudflareExtension.Account, CloudflareExtension.OriginCert) in
                guard case .found(let cert) = read else {
                    throw ifMissing.map { CloudflareAPIClient.APIError(message: $0, codes: []) }
                        ?? Self.certProblem(read)
                }
                let client = CloudflareAPIClient(token: cert.apiToken)
                let zone = try Self.cloudflareStep("Reading the domain") { try client.zone(id: cert.zoneID) }
                let tunnel = try Self.cloudflareStep("Finding or creating this Mac's tunnel") {
                    try client.tunnel(named: name, account: cert.accountID)
                        ?? client.createTunnel(named: name, account: cert.accountID)
                }
                return (CloudflareExtension.Account(zone: zone.name, zoneID: cert.zoneID, accountID: cert.accountID,
                                                    tunnelID: tunnel), cert)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                state.busy = nil
                switch result {
                case .success(let (account, cert)):
                    var settings = account.settings
                    settings[CloudflareExtension.leftRecordsKey] = self.config.settings[id]?[CloudflareExtension.leftRecordsKey]
                    self.config.settings[id] = settings
                    self.saveConfig()
                    state.cert = cert
                    state.message = nil
                    state.checkedAt = .distantPast
                    state.startedAt = .distantPast
                    state.applyFailedAt = .distantPast
                    HostLog.write("extensions: cloudflare signed in to \(account.zone), tunnel \(name)")
                    self.syncJoins()
                case .failure(let error):
                    state.message = error.localizedDescription
                    HostLog.write("extensions: cloudflare sign-in failed: \(error.localizedDescription)")
                }
            }
        }
    }
}
