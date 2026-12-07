import Foundation

/// Published ports must not depend on the Mac's global route to the VM
/// network: TCP goes over the vsock agent, UDP is pinned to the VM interface.
extension TestRunner {
    static func portForward() {
        guestPortAgentContract()
        vmInterfaceLookup()
        listenSockets()
        udpFlowRoundTrip()
        listenerRebind()
        udpDestinations()
    }

    /// A port is bound again only once the old socket has closed: binding it
    /// at once failed (EADDRINUSE) and the publish was down until the next
    /// reconcile.
    private static func listenerRebind() {
        guard case .success(let fd) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_STREAM)
        else { return expect(false, "listener rebind: opens") }
        let port = boundPort(fd)
        let queue = DispatchQueue(label: "test.rebind")
        let source = ListeningSocketSource(fd: fd, queue: queue) {}
        let closed = DispatchSemaphore(value: 0)
        var rebound = false
        source.stop {
            if case .success(let again) = PortForwardListenSocket.open(address: "127.0.0.1", port: port, type: SOCK_STREAM) {
                rebound = true
                close(again)
            }
            closed.signal()
        }
        expect(closed.wait(timeout: .now() + 2) == .success && rebound,
               "listener rebind: port is free once stop reports it closed")

        // Through PortForwarder: same listen address, new guest address
        // (`-p 8080:80` becomes `-p 192.168.64.5:8080:80`), so the new socket
        // needs exactly the address the old one still holds.
        guard case .success(let probe) = PortForwardListenSocket.open(address: "::", port: 0, type: SOCK_STREAM)
        else { return expect(false, "listener rebind: free port") }
        let freePort = boundPort6(probe)
        close(probe)
        let forwarder = PortForwarder { _, completion in completion(.failure(POSIXError(.ECONNREFUSED))) }
        let lock = NSLock()
        var lastPorts: [UInt16] = []
        forwarder.onPortsChanged = { ports in lock.withLock { lastPorts = ports } }
        let before = DockerAPIClient.PortBinding(listenAddress: DockerAPIClient.wildcardAddress, guestAddress: "127.0.0.1")
        let after = DockerAPIClient.PortBinding(listenAddress: DockerAPIClient.wildcardAddress, guestAddress: "192.168.64.5")
        forwarder.sync(tcp: [freePort: before], udp: [:])
        forwarder.sync(tcp: [freePort: after], udp: [:])
        Thread.sleep(forTimeInterval: 0.5)
        expect(lock.withLock { lastPorts.contains(freePort) },
               "port forward: changed publish is listening again without waiting for the next reconcile")
        forwarder.stopAll()
        Thread.sleep(forTimeInterval: 0.2)
    }

    private static func udpDestinations() {
        expectEqual(PortForwarder.udpDestination(guestAddress: "192.168.64.5", guestIP: "192.168.64.36"), "192.168.64.5",
                    "udp forward: a publish on a specific guest IP goes to that IP")
        expectEqual(PortForwarder.udpDestination(guestAddress: "127.0.0.1", guestIP: "192.168.64.36"), "192.168.64.36",
                    "udp forward: a wildcard publish goes to the guest IP")
        expectEqual(PortForwarder.udpDestination(guestAddress: "::1", guestIP: nil), nil,
                    "udp forward: nothing until the guest IP is known")
    }

    private static func boundPort6(_ fd: Int32) -> UInt16 {
        var storage = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: storage.sin6_port)
    }

    /// Host header and guest script agree, and fresh images make the script executable.
    private static func guestPortAgentContract() {
        expectEqual(String(decoding: TCPPortForwardListener.header(guestAddress: "127.0.0.1", port: 8080), as: UTF8.self),
                    "tcp 127.0.0.1 8080\n", "port forward: header is one 'tcp <address> <port>' line")
        guard let guest = ImageBuilderCLI.locateGuestDirectory() else {
            expect(false, "port forward: guest/ directory found")
            return
        }
        let rootfs = guest.appendingPathComponent("rootfs", isDirectory: true)
        let agent = (try? String(contentsOf: rootfs.appendingPathComponent("etc/init.d/dockz-agent"), encoding: .utf8)) ?? ""
        expect(agent.contains("VSOCK-LISTEN:\(TCPPortForwardListener.guestAgentVsockPort)")
               && agent.contains("EXEC:/usr/local/bin/dockz-port-connect"),
               "port forward: agent listens on the vsock port the host dials")
        let script = (try? String(contentsOf: rootfs.appendingPathComponent("usr/local/bin/dockz-port-connect"), encoding: .utf8)) ?? ""
        expect(script.contains("read -r proto address port") && script.contains("TCP4:$address:$port")
               && script.contains("TCP6:[$address]:$port"),
               "port forward: guest script reads the header and dials the published address")
        // stdin and stdout are one socket: only shutdown() passes a server's
        // close (or a refused backend) on to the Mac client instead of hanging it.
        expect(script.components(separatedBy: "exec socat -t 2147483 FD:0,shut-down ").count - 1 == 2,
               "port forward: guest relay half-closes with shutdown(), both address families")
        expect(GuestRootfsSync.bundledFiles(rootfs: rootfs)
                .first { $0.path == "usr/local/bin/dockz-port-connect" }?.executable == true,
               "port forward: script reaches existing VMs executable")

        // Sync compares content, not mode, so a fresh image must chmod every
        // helper itself — by directory, so a new helper can't be left out.
        for buildFile in ["Dockerfile", "provision-inside-vm.sh"] {
            let text = (try? String(contentsOf: guest.appendingPathComponent(buildFile), encoding: .utf8)) ?? ""
            for directory in GuestRootfsSync.executableDirectories {
                expect(text.contains("/\(directory)*"), "image build: \(buildFile) makes every \(directory) file executable")
            }
        }
    }

    private static func vmInterfaceLookup() {
        func ip(_ text: String) -> UInt32 { VMNetworkInterface.parseIPv4(text) ?? 0 }
        let candidates: [VMNetworkInterface.Candidate] = [
            .init(name: "lo0", address: ip("127.0.0.1"), netmask: ip("255.0.0.0")),
            .init(name: "en0", address: ip("10.1.2.3"), netmask: ip("255.255.255.0")),
            .init(name: "utun4", address: ip("192.168.64.9"), netmask: ip("255.255.255.255")),
            .init(name: "bridge100", address: ip("192.168.64.1"), netmask: ip("255.255.255.0")),
        ]
        expectEqual(VMNetworkInterface.interfaceName(containing: ip("192.168.64.36"), among: candidates), "bridge100",
                    "vm interface: the bridge on the guest's subnet, not a /32 tunnel")
        expectEqual(VMNetworkInterface.interfaceName(containing: ip("172.16.0.5"), among: candidates), nil,
                    "vm interface: none when no subnet holds the guest")
        expectEqual(VMNetworkInterface.parseIPv4("not-an-ip"), nil, "vm interface: bad IP rejected")
    }

    private static func listenSockets() {
        expectEqual(PortForwardListenSocket.family(forListenAddress: DockerAPIClient.loopbackAddress), .ipv4Loopback,
                    "listen socket: loopback publish stays on loopback")
        expectEqual(PortForwardListenSocket.family(forListenAddress: DockerAPIClient.wildcardAddress), .dualStackWildcard,
                    "listen socket: wildcard publish listens on IPv4 and IPv6")

        // A port someone else holds must fail at bind time (it is logged),
        // not leave a dead listener that looks forwarded.
        guard case .success(let first) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_STREAM) else {
            expect(false, "listen socket: opens")
            return
        }
        defer { close(first) }
        let port = boundPort(first)
        if case .failure(let error) = PortForwardListenSocket.open(address: "127.0.0.1", port: port, type: SOCK_STREAM) {
            expectEqual(error.code, .EADDRINUSE, "listen socket: taken port reported as in use")
        } else {
            expect(false, "listen socket: taken port reported as in use")
        }
    }

    /// A datagram through UDPPortForwardListener reaches the target over the
    /// pinned interface (lo0 here) and the reply comes back to the client.
    private static func udpFlowRoundTrip() {
        let queue = DispatchQueue(label: "test.udp-forward")
        guard case .success(let echo) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_DGRAM) else {
            expect(false, "udp forward: echo socket opens")
            return
        }
        let echoPort = boundPort(echo)
        let echoSource = DispatchSource.makeReadSource(fileDescriptor: echo, queue: queue)
        echoSource.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(echo, &buffer, buffer.count, 0, $0, &length) }
            }
            guard count > 0 else { return }
            let reply = Array("echo:".utf8) + buffer[0..<count]
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(echo, reply, reply.count, 0, $0, length) }
            }
        }
        echoSource.setCancelHandler { close(echo) }
        echoSource.resume()
        defer { echoSource.cancel() }

        // The forwarder relays to the same port number on the guest, so the
        // listener here binds the echo port on the IPv6 wildcard socket.
        let loopbackIndex = if_nametoindex("lo0")
        let listener: UDPPortForwardListener
        do {
            listener = try UDPPortForwardListener(port: echoPort, address: DockerAPIClient.wildcardAddress, queue: queue) {
                ("127.0.0.1", loopbackIndex)
            }
        } catch {
            expect(false, "udp forward: listener binds (\(error))")
            return
        }
        defer { queue.sync { listener.stop() } }

        let client = socket(AF_INET6, SOCK_DGRAM, 0)
        defer { close(client) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = echoPort.bigEndian
        target.sin6_addr = in6addr_loopback
        let message = Array("ping".utf8)
        _ = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(client, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = recv(client, &buffer, buffer.count, 0)
        expectEqual(count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : "<no reply>", "echo:ping",
                    "udp forward: datagram relayed over the pinned interface and the reply returned")
    }

    private static func boundPort(_ fd: Int32) -> UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
    }
}
