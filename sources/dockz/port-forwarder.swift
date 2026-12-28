import Foundation

/// Mirrors published container ports on the Mac (the same trick Docker
/// Desktop uses so that `docker run -p 8080:80` is reachable at
/// localhost:8080 — and, like docker, from the network too, unless the port
/// was published on 127.0.0.1).
///
/// TCP goes to the guest over vsock (TCPPortForwardListener), UDP to the
/// guest IP pinned to the VM's bridge interface (UDPPortForwardListener).
/// Neither uses the Mac's global route to the VM network: VPN clients and
/// network changes delete that route, and every forwarded port then hung.
final class PortForwarder {
    private let queue = DispatchQueue(label: "com.nextagesoft.dockz.port-forwarder")
    private let relay: VsockClientRelay
    private var tcpListeners: [UInt16: TCPPortForwardListener] = [:]
    private var udpListeners: [UInt16: UDPPortForwardListener] = [:]
    /// Binding each live listener was made for, so a binding change rebinds.
    private var boundBindings: [String: DockerAPIClient.PortBinding] = [:]
    /// Ports that could not be bound, logged once until they stop being desired.
    private var reportedFailures: Set<String> = []
    private var guestIP: String?
    /// Last desired bindings, re-applied when a closing listener frees its port.
    private var desiredTCP: DockerAPIClient.PortBindings = [:]
    private var desiredUDP: DockerAPIClient.PortBindings = [:]
    /// "tcp/80"-style keys of listeners stopped but not yet closed: their
    /// port is still bound, so it is bound again only once they close.
    private var closing: Set<String> = []

    /// Fires on an arbitrary queue with the sorted list of forwarded TCP ports
    /// (used for the menu-bar summary).
    var onPortsChanged: (([UInt16]) -> Void)?

    /// Fires on an arbitrary queue with the "tcp/80"-style keys of the ports
    /// that could not be bound, each time that changes. They are tried again on
    /// every sync.
    var onFailuresChanged: ((Set<String>) -> Void)?
    private var toldFailures: Set<String> = []

    init(connectVsock: @escaping DockerSocketBridge.VsockConnect) {
        relay = VsockClientRelay(vsockPort: TCPPortForwardListener.guestAgentVsockPort,
                                 connectVsock: connectVsock, queue: queue)
    }

    func setGuestIP(_ ip: String?) {
        queue.async { self.guestIP = ip }
    }

    func sync(tcp: DockerAPIClient.PortBindings, udp: DockerAPIClient.PortBindings) {
        queue.async {
            self.desiredTCP = tcp
            self.desiredUDP = udp
            self.apply()
        }
    }

    private func apply() {
        syncTCP(desired: desiredTCP)
        syncUDP(desired: desiredUDP)
        forgetFailures(notIn: desiredTCP, udp: desiredUDP)
        onPortsChanged?(tcpListeners.keys.sorted())
        tellFailures()
    }

    private func tellFailures() {
        guard reportedFailures != toldFailures else { return }
        toldFailures = reportedFailures
        onFailuresChanged?(reportedFailures)
    }

    /// Called on `queue` when a stopped listener has really closed its port.
    private func listenerClosed(_ key: String) {
        closing.remove(key)
        apply()
    }

    func stopAll() {
        queue.async {
            self.desiredTCP = [:]
            self.desiredUDP = [:]
            self.tcpListeners.values.forEach { $0.stop() }
            self.udpListeners.values.forEach { $0.stop() }
            self.tcpListeners.removeAll()
            self.udpListeners.removeAll()
            self.boundBindings.removeAll()
            self.reportedFailures.removeAll()
            self.onPortsChanged?([])
            self.tellFailures()
        }
    }

    // MARK: - Queue-confined

    private func syncTCP(desired: DockerAPIClient.PortBindings) {
        for (port, listener) in tcpListeners where desired[port] != boundBindings["tcp/\(port)"] {
            let key = "tcp/\(port)"
            closing.insert(key)
            listener.stop { [weak self] in self?.listenerClosed(key) }
            tcpListeners.removeValue(forKey: port)
            boundBindings.removeValue(forKey: key)
        }
        for (port, binding) in desired where tcpListeners[port] == nil && !closing.contains("tcp/\(port)") {
            do {
                tcpListeners[port] = try TCPPortForwardListener(port: port, binding: binding, relay: relay, queue: queue)
                boundBindings["tcp/\(port)"] = binding
                reportedFailures.remove("tcp/\(port)")
            } catch {
                reportOnce("tcp/\(port)", address: binding.listenAddress, error: error)
            }
        }
    }

    private func syncUDP(desired: DockerAPIClient.PortBindings) {
        for (port, listener) in udpListeners where desired[port] != boundBindings["udp/\(port)"] {
            let key = "udp/\(port)"
            closing.insert(key)
            listener.stop { [weak self] in self?.listenerClosed(key) }
            udpListeners.removeValue(forKey: port)
            boundBindings.removeValue(forKey: key)
        }
        for (port, binding) in desired where udpListeners[port] == nil && !closing.contains("udp/\(port)") {
            do {
                udpListeners[port] = try UDPPortForwardListener(port: port, address: binding.listenAddress, queue: queue) { [weak self] in
                    self?.udpTarget(guestAddress: binding.guestAddress)
                }
                boundBindings["udp/\(port)"] = binding
                reportedFailures.remove("udp/\(port)")
            } catch {
                reportOnce("udp/\(port)", address: binding.listenAddress, error: error)
            }
        }
    }

    /// Resolved per new UDP flow, so a changed guest IP or bridge is picked up.
    private func udpTarget(guestAddress: String) -> (ip: String, interfaceIndex: UInt32)? {
        guard let ip = Self.udpDestination(guestAddress: guestAddress, guestIP: guestIP),
              let interface = VMNetworkInterface.hostInterface(forGuestIP: ip) else { return nil }
        return (ip, interface.index)
    }

    /// UDP is sent over the VM network, so it goes to the guest address the
    /// port is published on when that is a specific IPv4 address (e.g.
    /// `-p 192.168.64.5:53:53/udp`). Wildcard publishes (dialled at the
    /// guest's loopback by TCP) answer on the guest IP. Ports published only
    /// on the guest's loopback can't be reached from the VM network at all.
    static func udpDestination(guestAddress: String, guestIP: String?) -> String? {
        let isLoopback = guestAddress == DockerAPIClient.loopbackAddress || guestAddress == "::1"
        if !isLoopback, VMNetworkInterface.parseIPv4(guestAddress) != nil { return guestAddress }
        return guestIP
    }

    private func reportOnce(_ key: String, address: String, error: Error) {
        guard reportedFailures.insert(key).inserted else { return }
        HostLog.write("port forward: cannot listen on \(address) \(key) (\(error.localizedDescription))")
    }

    private func forgetFailures(notIn tcp: DockerAPIClient.PortBindings, udp: DockerAPIClient.PortBindings) {
        reportedFailures = reportedFailures.filter { key in
            let parts = key.split(separator: "/")
            guard parts.count == 2, let port = UInt16(parts[1]) else { return false }
            return parts[0] == "tcp" ? tcp[port] != nil : udp[port] != nil
        }
    }
}
