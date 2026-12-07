import Foundation
import Virtualization

/// Relays accepted host sockets to a guest vsock port: connect (retrying
/// briefly while the guest agent starts), send an optional header, then pump
/// bytes both ways with FDBridge. Shared by docker.sock (2375) and published
/// TCP ports (2379), so neither depends on the Mac's route to the VM's IP.
final class VsockClientRelay {
    typealias VsockConnect = DockerSocketBridge.VsockConnect

    private let vsockPort: UInt32
    private let connectVsock: VsockConnect
    private let queue: DispatchQueue
    private var bridges: [UUID: FDBridge] = [:]

    /// Connect attempts 1 s apart before a client is dropped. Covers dockerd
    /// still booting and the agent restart GuestRootfsSync triggers.
    static let connectAttempts = 4

    init(vsockPort: UInt32, connectVsock: @escaping VsockConnect, queue: DispatchQueue) {
        self.vsockPort = vsockPort
        self.connectVsock = connectVsock
        self.queue = queue
    }

    /// Takes ownership of `clientFD`: it is closed when the relay ends or the
    /// guest cannot be reached.
    func relay(clientFD: Int32, header: Data? = nil, onUnreachable: (() -> Void)? = nil) {
        connect(clientFD: clientFD, header: header, attempt: 1, onUnreachable: onUnreachable)
    }

    private func connect(clientFD: Int32, header: Data?, attempt: Int, onUnreachable: (() -> Void)?) {
        connectVsock(vsockPort) { [weak self] result in
            guard let self else {
                close(clientFD)
                return
            }
            self.queue.async {
                switch result {
                case .success(let connection):
                    self.start(clientFD: clientFD, guest: connection, header: header)
                case .failure:
                    if attempt < Self.connectAttempts {
                        self.queue.asyncAfter(deadline: .now() + 1.0) {
                            self.connect(clientFD: clientFD, header: header, attempt: attempt + 1,
                                         onUnreachable: onUnreachable)
                        }
                    } else {
                        close(clientFD)
                        onUnreachable?()
                    }
                }
            }
        }
    }

    private func start(clientFD: Int32, guest connection: VZVirtioSocketConnection, header: Data?) {
        let guestFD = connection.fileDescriptor
        if let header, !Self.writeAll(guestFD, header) {
            close(clientFD)
            connection.close()
            return
        }
        let id = UUID()
        let bridge = FDBridge(firstFD: clientFD, secondFD: guestFD) { [weak self] in
            close(clientFD)
            connection.close()
            self?.queue.async { self?.bridges.removeValue(forKey: id) }
        }
        bridges[id] = bridge
    }

    /// Blocking write of a short header. The vsock fd may be non-blocking, so
    /// it is switched to blocking first (FDBridge would do the same next).
    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 && (flags & O_NONBLOCK) != 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var value: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 && errno == EINTR { continue }
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }
}
