import Foundation

/// Keeps each cluster master's kubeconfig pointed at its localhost forward
/// (MachineAPIForwarder) and runs that forward while the machine is up.
///
/// The kubeconfig used to name the machine's IP, which needs the Mac's global
/// route to the VM network: VPN clients and network changes delete it, and
/// kubectl then hung. A kubeconfig fetched before this change is rewritten at
/// the machine's next boot.
enum KubeconfigLocalForward {
    /// A name in the API server certificate of both k3s and kubeadm, so TLS
    /// verifies although kubectl dials 127.0.0.1.
    static let tlsServerName = "kubernetes"

    /// Points every cluster `server:` at 127.0.0.1:<port> and sets
    /// `tls-server-name` beside it. Idempotent.
    static func rewrite(_ config: String, localPort: UInt16) -> String {
        var output: [String] = []
        for line in config.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("tls-server-name:") { continue }   // re-added below
            guard trimmed.hasPrefix("server:") else {
                output.append(line)
                continue
            }
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            output.append("\(indent)server: https://127.0.0.1:\(localPort)")
            output.append("\(indent)tls-server-name: \(tlsServerName)")
        }
        return output.joined(separator: "\n")
    }
}

extension MachineManager {
    /// The machine's forward port, assigned once and kept in machine.json so
    /// the kubeconfig stays valid across boots.
    func apiForwardPort(for name: String) -> UInt16? {
        var meta = loadMeta(name: name)
        if let port = meta.apiForwardPort { return port }
        guard let port = MachineAPIForwarder.freeLocalPort() else { return nil }
        meta.apiForwardPort = port
        saveMeta(name: name, meta)
        return port
    }

    /// Writes `config` (or rewrites the saved kubeconfig) to use the local
    /// forward, then runs the forward. No-op for machines without one, and
    /// for machines no longer running (a kubeconfig fetch can finish late).
    func startAPIForward(name: String, ip: String?, freshConfig config: String? = nil) {
        guard isRunning(name) else { return }
        let url = kubeconfigURL(for: name)
        guard let current = config ?? (try? String(contentsOf: url, encoding: .utf8)),
              var port = apiForwardPort(for: name) else { return }

        if let running = apiForwarders[name], running.localPort == port {
            running.setGuestIP(ip)
        } else {
            apiForwarders.removeValue(forKey: name)?.stop()
            var forwarder = try? MachineAPIForwarder(localPort: port, guestIP: ip)
            if forwarder == nil, let fresh = MachineAPIForwarder.freeLocalPort() {
                // Another app holds the saved port: move to a free one.
                HostLog.write("machine \(name): kubectl port \(port) is taken — moving to \(fresh)")
                port = fresh
                var meta = loadMeta(name: name)
                meta.apiForwardPort = port
                saveMeta(name: name, meta)
                forwarder = try? MachineAPIForwarder(localPort: port, guestIP: ip)
            }
            if let forwarder {
                apiForwarders[name] = forwarder
            } else {
                HostLog.write("machine \(name): could not listen for kubectl on 127.0.0.1:\(port)")
            }
        }

        let rewritten = KubeconfigLocalForward.rewrite(current, localPort: port)
        if rewritten != current || config != nil {
            try? rewritten.write(to: url, atomically: true, encoding: .utf8)
        }
        // Cluster-admin credentials: readable by this user only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func stopAPIForward(name: String) {
        apiForwarders.removeValue(forKey: name)?.stop()
    }
}
