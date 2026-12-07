import Foundation

/// One published TCP port on the Mac. Every accepted connection goes to the
/// guest over vsock (agent port 2379, `dockz-port-connect`), never to the VM's
/// IP: VPN clients and network changes can delete the Mac's route to the VM
/// network, and then every forward through the IP hung until it timed out.
final class TCPPortForwardListener {
    static let guestAgentVsockPort: UInt32 = 2379

    let port: UInt16
    private var listener: ListeningSocketSource?

    /// Unreachable-agent notes per port, at most one per interval: a browser
    /// opens many connections, and each would otherwise log a line.
    static let unreachableLogInterval: TimeInterval = 60

    /// The header `dockz-port-connect` reads before the raw stream.
    static func header(guestAddress: String, port: UInt16) -> Data {
        Data("tcp \(guestAddress) \(port)\n".utf8)
    }

    /// Fails with the errno of socket/bind/listen (EADDRINUSE when the port is taken).
    init(port: UInt16, binding: DockerAPIClient.PortBinding, relay: VsockClientRelay, queue: DispatchQueue) throws {
        let fd = try PortForwardListenSocket.open(address: binding.listenAddress, port: port, type: SOCK_STREAM).get()
        self.port = port
        let header = Self.header(guestAddress: binding.guestAddress, port: port)
        var lastUnreachableLog: Date?   // touched only on `queue`
        listener = ListeningSocketSource(fd: fd, queue: queue) {
            while true {
                let clientFD = accept(fd, nil, nil)
                guard clientFD >= 0 else { return }
                relay.relay(clientFD: clientFD, header: header) {
                    if let last = lastUnreachableLog, Date().timeIntervalSince(last) < Self.unreachableLogInterval { return }
                    lastUnreachableLog = Date()
                    HostLog.write("port forward: guest agent unreachable for tcp/\(port) — connections dropped")
                }
            }
        }
    }

    /// `onClosed` runs on the listener's queue once the port is free again.
    func stop(onClosed: (() -> Void)? = nil) {
        listener?.stop(onClosed: onClosed)
    }
}
