import Foundation

/// Forwards 127.0.0.1:<local port> on the Mac to a machine's Kubernetes API
/// (6443), pinned to the VM interface. The machine's kubeconfig points here,
/// so kubectl on the Mac keeps working when the Mac loses its route to the VM
/// network, and when the machine's DHCP address changes between boots.
final class MachineAPIForwarder {
    static let apiServerPort: UInt16 = 6443
    static let connectTimeout: TimeInterval = 5

    /// Opens the upstream connection to the guest IP (blocking, off main).
    typealias Upstream = (_ guestIP: String) -> Int32?
    static let pinnedAPIServer: Upstream = {
        PinnedTCPConnect.connect(ip: $0, port: apiServerPort, timeout: connectTimeout)
    }

    let localPort: UInt16
    private let upstream: Upstream
    private let listenerFD: Int32
    private var listener: ListeningSocketSource?
    private let lock = NSLock()
    private var guestIP: String?                 // guarded by lock
    private var bridges: [UUID: FDBridge] = [:]  // guarded by lock

    /// Fails with the errno of socket/bind/listen (EADDRINUSE when taken).
    init(localPort: UInt16, guestIP: String?, upstream: @escaping Upstream = pinnedAPIServer) throws {
        let fd = try PortForwardListenSocket.open(address: DockerAPIClient.loopbackAddress,
                                                  port: localPort, type: SOCK_STREAM).get()
        listenerFD = fd
        self.localPort = localPort
        self.guestIP = guestIP
        self.upstream = upstream
        listener = ListeningSocketSource(fd: fd, queue: DispatchQueue(label: "com.nextagesoft.dockz.kubectl-forward")) {
            [weak self] in self?.acceptPending()
        }
    }

    /// The machine's IP after a reboot. Updated in place: restarting the
    /// forward would rebind its port while the old socket still holds it.
    func setGuestIP(_ ip: String?) {
        lock.withLock { guestIP = ip }
    }

    func stop() {
        listener?.stop()
    }

    private func acceptPending() {
        while true {
            let client = accept(listenerFD, nil, nil)
            guard client >= 0 else { return }
            let ip = lock.withLock { guestIP }
            DispatchQueue.global().async { [weak self] in self?.relay(client: client, guestIP: ip) }
        }
    }

    private func relay(client: Int32, guestIP: String?) {
        guard let guestIP, let upstream = upstream(guestIP) else {
            close(client)
            return
        }
        // Created under the lock: a connection that ends at once runs onClose
        // on a bridge thread, and its removal must wait for the insert.
        let id = UUID()
        lock.withLock {
            bridges[id] = FDBridge(firstFD: client, secondFD: upstream) { [weak self] in
                close(client)
                close(upstream)
                self?.lock.withLock { _ = self?.bridges.removeValue(forKey: id) }
            }
        }
    }

    /// A free loopback port, for a machine that has none yet.
    static func freeLocalPort() -> UInt16? {
        guard case .success(let fd) = PortForwardListenSocket.open(
            address: DockerAPIClient.loopbackAddress, port: 0, type: SOCK_STREAM) else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return ok == 0 ? UInt16(bigEndian: address.sin_port) : nil
    }
}
