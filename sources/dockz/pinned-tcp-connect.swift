import Foundation

/// Opens a TCP connection to a VM's IP pinned to the Mac interface on the VM
/// network (IP_BOUND_IF). The interface's scoped route keeps working when a
/// VPN client or a network change deletes the global route to the VM network.
enum PinnedTCPConnect {
    /// Blocking: call off the main thread. Returns a connected blocking
    /// socket, or nil when the guest IP is on no local interface, refuses, or
    /// does not answer within `timeout`.
    static func connect(ip: String, port: UInt16, timeout: TimeInterval) -> Int32? {
        guard let interface = VMNetworkInterface.hostInterface(forGuestIP: ip) else { return nil }
        return connect(ip: ip, port: port, interfaceIndex: interface.index, timeout: timeout)
    }

    /// `interfaceIndex` nil connects through the Mac's normal routing (used
    /// to check the Mac's own reachability, see vm-network-egress-check.swift).
    static func connect(ip: String, port: UInt16, interfaceIndex: UInt32?, timeout: TimeInterval) -> Int32? {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let flags = fcntl(fd, F_GETFL)
        var pinned = true
        if var index = interfaceIndex {
            pinned = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0
        }
        guard pinned, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            close(fd)
            return nil
        }
        let started = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if started != 0 {
            // Non-blocking connect: wait for writability, then read the result.
            let pending = errno == EINPROGRESS
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard pending,
                  poll(&descriptor, 1, Int32(timeout * 1000)) == 1,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                close(fd)
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }
}
