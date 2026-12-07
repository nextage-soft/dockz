import Foundation

/// One published UDP port on the Mac. UDP cannot ride the vsock agent (socat
/// in the guest has no datagram framing), so it still goes to the VM's IP —
/// but each upstream socket is pinned to the VM's bridge interface with
/// IP_BOUND_IF, which keeps working when the global route to the VM network
/// is gone (the failure that made every forward hang).
///
/// Each client address gets its own upstream socket ("flow") so replies find
/// their way back. Flows idle for `idleTimeout` are closed.
final class UDPPortForwardListener {
    /// Where datagrams go: the guest IP and the Mac interface index to pin to.
    typealias GuestTarget = () -> (ip: String, interfaceIndex: UInt32)?

    static let idleTimeout: TimeInterval = 120
    private static let maxDatagram = 65_535

    let port: UInt16
    private let listenerFD: Int32
    private var listener: ListeningSocketSource?
    private let queue: DispatchQueue
    private let target: GuestTarget
    private var flows: [Data: Flow] = [:]
    private var sweepTimer: DispatchSourceTimer?

    private final class Flow {
        let fd: Int32
        let source: DispatchSourceRead
        let client: Data          // raw sockaddr bytes of the Mac-side client
        var lastActive = Date()
        init(fd: Int32, source: DispatchSourceRead, client: Data) {
            self.fd = fd
            self.source = source
            self.client = client
        }
    }

    init(port: UInt16, address: String, queue: DispatchQueue, target: @escaping GuestTarget) throws {
        let fd = try PortForwardListenSocket.open(address: address, port: port, type: SOCK_DGRAM).get()
        self.port = port
        self.queue = queue
        self.target = target
        listenerFD = fd
        listener = ListeningSocketSource(fd: fd, queue: queue) { [weak self] in self?.receiveFromClients() }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.closeIdleFlows() }
        timer.resume()
        sweepTimer = timer
    }

    /// Call on `queue`. `onClosed` runs on `queue` once the port is free again.
    func stop(onClosed: (() -> Void)? = nil) {
        sweepTimer?.cancel()
        sweepTimer = nil
        listener?.stop(onClosed: onClosed)
        flows.values.forEach { $0.source.cancel() }
        flows.removeAll()
    }

    // MARK: - Queue-confined

    private func receiveFromClients() {
        var buffer = [UInt8](repeating: 0, count: Self.maxDatagram)
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(listenerFD, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count >= 0 else { return }   // EAGAIN: drained
            let client = withUnsafeBytes(of: &storage) { Data($0.prefix(Int(length))) }
            guard let flow = flows[client] ?? openFlow(for: client) else { continue }
            flow.lastActive = Date()
            _ = send(flow.fd, buffer, count, 0)
        }
    }

    private func openFlow(for client: Data) -> Flow? {
        guard let target = target() else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var index = target.interfaceIndex
        var guest = sockaddr_in()
        guest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        guest.sin_family = sa_family_t(AF_INET)
        guest.sin_port = port.bigEndian
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0,
              inet_pton(AF_INET, target.ip, &guest.sin_addr) == 1,
              withUnsafePointer(to: &guest, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                  }
              }) == 0 else {
            close(fd)
            return nil
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let flowSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let flow = Flow(fd: fd, source: flowSource, client: client)
        flowSource.setEventHandler { [weak self, weak flow] in
            guard let self, let flow else { return }
            self.relayReplies(of: flow)
        }
        flowSource.setCancelHandler { close(fd) }
        flowSource.resume()
        flows[client] = flow
        return flow
    }

    private func relayReplies(of flow: Flow) {
        var buffer = [UInt8](repeating: 0, count: Self.maxDatagram)
        while true {
            let count = recv(flow.fd, &buffer, buffer.count, 0)
            guard count >= 0 else { return }
            flow.lastActive = Date()
            flow.client.withUnsafeBytes { raw in
                _ = sendto(listenerFD, buffer, count, 0,
                           raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(raw.count))
            }
        }
    }

    private func closeIdleFlows() {
        let cutoff = Date().addingTimeInterval(-Self.idleTimeout)
        for (key, flow) in flows where flow.lastActive < cutoff {
            flow.source.cancel()
            flows.removeValue(forKey: key)
        }
    }
}
