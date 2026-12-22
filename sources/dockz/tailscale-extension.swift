import AppKit
import Foundation

/// Tailscale-specific parts of the Tailscale extension: its CLI in the VM,
/// what `tailscale status --json` says, and signing in through the browser.
/// The VM joins the user's tailnet as one node, "dockz-<this Mac>".
enum TailscaleExtension {
    static let id = "tailscale"
    static let socket = "/run/tailscale/tailscaled.sock"
    static let interface = "tailscale0"
    static let statusMarker = "DOCKZ-TS-STATUS"

    static var cli: String {
        "\(ExtensionCatalog.guestRoot)/\(id)/current/tailscale --socket=\(socket)"
    }

    /// What the UI needs from `tailscale status --json`.
    struct Status: Equatable {
        /// NeedsLogin, NeedsMachineAuth, Starting, Running, Stopped, NoState.
        let backendState: String
        let authURL: String?
        /// FQDN without the trailing dot, e.g. dockz-mac.tail1234.ts.net.
        let dnsName: String?
        let addresses: [String]
        let tailnet: String?

        var isRunning: Bool { backendState == "Running" }
        /// Signed in, waiting for a tailnet admin to approve the device.
        var needsApproval: Bool { backendState == "NeedsMachineAuth" }
        var needsLogin: Bool { backendState == "NeedsLogin" || backendState == "NoState" }
        var ipv4: String? { addresses.first { $0.contains(".") } }
    }

    static func parseStatus(_ json: String) -> Status? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = object["BackendState"] as? String else { return nil }
        let me = object["Self"] as? [String: Any]
        let dns = (me?["DNSName"] as? String).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        let tailnet = (object["CurrentTailnet"] as? [String: Any])?["Name"] as? String
        let url = object["AuthURL"] as? String
        return Status(backendState: state,
                      authURL: url?.isEmpty == false ? url : nil,
                      dnsName: dns?.isEmpty == false ? dns : nil,
                      addresses: me?["TailscaleIPs"] as? [String] ?? [],
                      tailnet: tailnet?.isEmpty == false ? tailnet : nil)
    }

    /// Everything the app reads from the VM about Tailscale, in one shell
    /// call: the node, what serve forwards, and the fence's allow list.
    struct GuestState: Equatable {
        var status: Status?
        /// Node port → "ip:port".
        var serving: [Int: String] = [:]
        /// The fence's last list. nil when it is not in place: never applied,
        /// or its rules are gone (the list file alone is not trusted).
        var fence: [String]?
    }

    /// Same node and addresses after an update, or it would be a new device
    /// to the tailnet and every shared address would change.
    static let health = ExtensionHealthSpec(
        script: "echo \(statusMarker)-BEGIN; \(cli) status --json </dev/null 2>/dev/null; echo; echo \(statusMarker)-END",
        parse: { output in
            guard let status = parseGuestState(output).status else { return .init() }
            return .init(answers: true, connected: status.isRunning,
                         identity: ([status.dnsName ?? ""] + status.addresses.sorted()).joined(separator: " "))
        })

    static let fenceScript = "/usr/local/bin/dockz-ext-fence"
    static let fenceNone = "none"

    static var guestStateScript: String {
        """
        echo \(statusMarker)-BEGIN; \(cli) status --json </dev/null 2>/dev/null; echo; echo \(statusMarker)-END
        echo \(statusMarker)-SERVE-BEGIN; \(cli) serve status --json </dev/null 2>/dev/null; echo; echo \(statusMarker)-SERVE-END
        if [ -f /run/dockz-fence/\(interface) ] && [ "$(\(fenceScript) --check \(interface))" = ok ]
        then echo "\(statusMarker)-FENCE $(cat /run/dockz-fence/\(interface))"
        else echo "\(statusMarker)-FENCE \(fenceNone)"; fi
        """
    }

    static func parseGuestState(_ output: String) -> GuestState {
        var state = GuestState()
        state.status = section("", in: output).flatMap(parseStatus)
        state.serving = section("-SERVE", in: output).map(parseServing) ?? [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("\(statusMarker)-FENCE") else { continue }
            let words = text.split(separator: " ").dropFirst().map(String.init)
            state.fence = words == [fenceNone] ? nil : words
        }
        return state
    }

    private static func section(_ name: String, in output: String) -> String? {
        guard let begin = output.range(of: "\(statusMarker)\(name)-BEGIN"),
              let end = output.range(of: "\(statusMarker)\(name)-END", range: begin.upperBound..<output.endIndex)
        else { return nil }
        return String(output[begin.upperBound..<end.lowerBound])
    }

    /// `tailscale serve status --json`: {"TCP": {"8080": {"TCPForward": "172.17.0.2:80"}}}.
    /// Entries without TCPForward (web handlers) are not DockZ's and are left out.
    static func parseServing(_ json: String) -> [Int: String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tcp = object["TCP"] as? [String: Any] else { return [:] }
        var serving: [Int: String] = [:]
        for (port, value) in tcp {
            guard let number = Int(port), let forward = (value as? [String: Any])?["TCPForward"] as? String
            else { continue }
            serving[number] = forward
        }
        return serving
    }

    static let servedMarker = "DOCKZ-TS-SERVED"
    static let serveFailedMarker = "DOCKZ-TS-SERVE-FAILED"

    /// Applies the changes: stop forwards, start forwards, then the fence.
    /// Every value is a number or an address the plan built, quoted anyway.
    static func applyScript(_ changes: TailscaleJoinPlan.Changes) -> String {
        var lines: [String] = []
        for port in changes.stop {
            lines.append("\(cli) serve --tcp=\(port) off </dev/null >/dev/null 2>&1")
        }
        for forward in changes.start {
            let target = ExtensionGuestScripts.quoted("tcp://\(forward.destination)")
            lines.append("if out=$(\(cli) serve --bg --tcp=\(forward.nodePort) \(target) </dev/null 2>&1); "
                         + "then echo '\(servedMarker) \(forward.nodePort)'; "
                         + "else echo \"\(serveFailedMarker) \(forward.nodePort) $(echo \"$out\" | head -1)\"; fi")
        }
        if let fence = changes.fence {
            let arguments = ([interface] + fence).map(ExtensionGuestScripts.quoted).joined(separator: " ")
            lines.append("\(fenceScript) \(arguments)")
        }
        return lines.joined(separator: "\n")
    }

    /// Node ports whose serve command failed, with serve's first line.
    static func failedForwards(in output: String) -> [(port: Int, reason: String)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix(serveFailedMarker + " ") else { return nil }
            let rest = text.dropFirst(serveFailedMarker.count + 1)
            let parts = rest.split(separator: " ", maxSplits: 1)
            guard let first = parts.first, let port = Int(first) else { return nil }
            return (port, parts.count > 1 ? String(parts[1]) : "")
        }
    }

    /// The node name for this Mac: "dockz-" and the Mac's name, as a DNS label.
    static func hostname(forMacName name: String) -> String {
        var label = ""
        var lastWasDash = false
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        for character in folded.lowercased().unicodeScalars {
            if character.isASCII, CharacterSet.alphanumerics.contains(character) {
                label.unicodeScalars.append(character)
                lastWasDash = false
            } else if !lastWasDash, !label.isEmpty {
                label.append("-")
                lastWasDash = true
            }
        }
        while label.hasSuffix("-") { label.removeLast() }
        let trimmed = String(label.prefix(40))
        return trimmed.isEmpty ? "dockz" : "dockz-" + trimmed
    }

    /// Starts `tailscale up` detached: it waits until the user finishes
    /// signing in, far longer than the guest shell's 30 s. The sign-in URL
    /// then shows up in `status --json`. DNS stays the VM's own
    /// (--accept-dns=false): Tailscale would otherwise rewrite the VM's
    /// resolv.conf, which dockerd and every container use. Its own firewall
    /// rules stay off (--netfilter-mode=off): it puts an accept for
    /// tailscale0 at the top of FORWARD, ahead of Docker and of the fence,
    /// which would let every container out. The fence does that job.
    ///
    /// `loginServer` is a self-hosted control server (Headscale), nil for
    /// Tailscale's own. It must pass isValidLoginServer.
    static func signInScript(hostname: String, loginServer: String? = nil) -> String {
        let log = "\(ExtensionCatalog.guestRoot)/\(id)/up.log"
        var up = "\(cli) up --reset --hostname=\(hostname) --accept-dns=false --netfilter-mode=off"
        if let loginServer { up += " --login-server=\(loginServer)" }
        return """
        pkill -f '[t]ailscale --socket=\(socket) up' 2>/dev/null
        setsid sh -c \(ExtensionGuestScripts.quoted("\(up) >\(log) 2>&1")) </dev/null >/dev/null 2>&1 &
        echo \(statusMarker)-SIGNIN
        """
    }

    static let loginServerKey = "loginServer"

    /// An http(s) URL with a host and nothing a shell or Tailscale would
    /// read as more than one argument.
    static func isValidLoginServer(_ text: String) -> Bool {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false,
              url.query == nil, url.user == nil else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:/")
        return text.unicodeScalars.allSatisfy(allowed.contains)
    }

    static var signOutScript: String {
        "pkill -f '[t]ailscale --socket=\(socket) up' 2>/dev/null; \(cli) logout </dev/null >/dev/null 2>&1; echo \(statusMarker)-SIGNOUT"
    }
}

/// Sign-in state of the Tailscale extension, polled from the VM.
@MainActor
final class TailscaleController: ObservableObject {
    @Published private(set) var status: TailscaleExtension.Status?
    @Published private(set) var serving: [Int: String] = [:]
    private(set) var fence: [String]?
    @Published private(set) var signingIn = false
    @Published private(set) var message: String?

    var shellProvider: () -> DockerAPIClient.VsockConnect? = { nil }
    /// Where a change to the VM gets its shell, with the reason told to the
    /// user when there is none (ExtensionStore.shellForChange).
    var shellForChange: () -> DockerAPIClient.VsockConnect? = { nil }
    /// See ExtensionStore.session.
    private var session = 0
    private var openedURL: String?
    private var pollDeadline: Date?
    private var pollTimer: Timer?
    private var refreshing = false

    /// How long to wait for the user to finish signing in.
    static let signInTimeout: TimeInterval = 10 * 60

    func refresh(completion: (() -> Void)? = nil) {
        // One question at a time: a slow answer must not pile up polls.
        guard let connect = shellProvider(), !refreshing else { return }
        refreshing = true
        let asked = session
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let output = ExtensionStore.runShell(TailscaleExtension.guestStateScript, connect: connect)
            let state = output.map(TailscaleExtension.parseGuestState)
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                guard self.session == asked else { return }
                self.update(state ?? TailscaleExtension.GuestState())
                completion?()
            }
        }
    }

    func update(_ state: TailscaleExtension.GuestState) {
        if status != state.status { status = state.status }
        if serving != state.serving { serving = state.serving }
        fence = state.fence
    }

    /// The VM went away, and what it said about Tailscale with it.
    func engineStopped() {
        session += 1
        update(TailscaleExtension.GuestState())
        stopPolling(message: signingIn ? "The VM stopped before the sign-in finished. Sign in again." : nil)
    }

    /// `loginServer`: a Headscale URL, nil for Tailscale's own servers.
    func signIn(loginServer: String? = nil) {
        guard !signingIn, let connect = shellForChange() else { return }
        if let loginServer, !TailscaleExtension.isValidLoginServer(loginServer) {
            message = "The login server must be a URL like https://headscale.example.com"
            return
        }
        signingIn = true
        openedURL = nil
        message = "Starting sign-in…"
        pollDeadline = Date().addingTimeInterval(Self.signInTimeout)
        let asked = session
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Host.current() can take seconds (it asks the network): off the main thread.
            let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let script = TailscaleExtension.signInScript(hostname: TailscaleExtension.hostname(forMacName: name),
                                                         loginServer: loginServer)
            _ = ExtensionStore.runShell(script, connect: connect)
            DispatchQueue.main.async {
                // Cancelled, or the VM stopped, while it was starting.
                guard let self, self.session == asked, self.signingIn else { return }
                self.startPolling()
            }
        }
    }

    func cancelSignIn() {
        stopPolling(message: nil)
    }

    func signOut() {
        guard let connect = shellForChange() else { return }
        stopPolling(message: nil)
        message = "Signing out…"
        let asked = session
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let output = ExtensionStore.runShell(TailscaleExtension.signOutScript, connect: connect)
            HostLog.write("extensions: tailscale \(output == nil ? "sign-out got no answer" : "signed out")")
            DispatchQueue.main.async {
                guard let self, self.session == asked else { return }
                self.message = output == nil ? "The VM did not answer, so it may still be signed in. Try again." : nil
                self.refresh()
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    private func poll() {
        guard signingIn else { return }
        if let deadline = pollDeadline, Date() > deadline {
            stopPolling(message: "Sign-in timed out. Try again.")
            return
        }
        refresh { [weak self] in
            guard let self, self.signingIn, let status = self.status else { return }
            if status.isRunning {
                HostLog.write("extensions: tailscale signed in as \(status.dnsName ?? "?")")
                self.stopPolling(message: nil)
            } else if status.needsApproval {
                self.message = "Signed in. Waiting for your tailnet admin to approve this device."
            } else if let url = status.authURL, url != self.openedURL, let link = URL(string: url),
                      link.scheme == "https" {
                self.openedURL = url
                NSWorkspace.shared.open(link)
                self.message = "Finish signing in in your browser."
            }
        }
    }

    private func stopPolling(message: String?) {
        pollTimer?.invalidate()
        pollTimer = nil
        signingIn = false
        self.message = message
    }
}
