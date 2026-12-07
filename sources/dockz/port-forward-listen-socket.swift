import Foundation

/// Opens the Mac-side socket a published port listens on. Mirrors what the
/// previous NWListener did: the wildcard address becomes one dual-stack IPv6
/// socket (`*:port`, reachable over IPv4 and IPv6, from the network too, like
/// `docker run -p`), loopback stays IPv4 127.0.0.1 only.
enum PortForwardListenSocket {
    enum Family: Equatable {
        case dualStackWildcard
        case ipv4Loopback
    }

    /// Addresses come from DockerAPIClient.listenAddress (wildcard or loopback).
    static func family(forListenAddress address: String) -> Family {
        address == DockerAPIClient.loopbackAddress ? .ipv4Loopback : .dualStackWildcard
    }

    /// A bound, non-blocking socket (listening, for SOCK_STREAM), or the errno
    /// that stopped it — EADDRINUSE when something else owns the port.
    static func open(address: String, port: UInt16, type: Int32) -> Result<Int32, POSIXError> {
        let family = family(forListenAddress: address)
        let fd = socket(family == .ipv4Loopback ? AF_INET : AF_INET6, type, 0)
        guard fd >= 0 else { return .failure(currentError()) }

        var on: Int32 = 1
        var off: Int32 = 0
        let size = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, size)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size)

        let bound: Int32
        switch family {
        case .ipv4Loopback:
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .dualStackWildcard:
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, size)
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard bound == 0, type != SOCK_STREAM || listen(fd, 128) == 0 else {
            let error = currentError()
            close(fd)
            return .failure(error)
        }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        return .success(fd)
    }

    private static func currentError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
