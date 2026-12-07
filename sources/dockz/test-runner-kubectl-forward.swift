import Foundation

/// kubectl on the Mac reaches a cluster master through a localhost forward
/// pinned to the VM interface, never through the Mac's route to the VM IP.
extension TestRunner {
    static func kubectlForward() {
        kubeconfigRewrite()
        pinnedConnectAndForward()
    }

    private static func kubeconfigRewrite() {
        let k3s = """
        apiVersion: v1
        clusters:
        - cluster:
            certificate-authority-data: QUJD
            server: https://127.0.0.1:6443
          name: default
        """
        let rewritten = KubeconfigLocalForward.rewrite(k3s, localPort: 51234)
        expect(rewritten.contains("    server: https://127.0.0.1:51234\n    tls-server-name: kubernetes"),
               "kubeconfig: server is the local forward, TLS checks a name the cert holds")
        expect(rewritten.contains("certificate-authority-data: QUJD"), "kubeconfig: other fields kept")
        expectEqual(KubeconfigLocalForward.rewrite(rewritten, localPort: 51234), rewritten,
                    "kubeconfig: rewrite is idempotent")
        // A kubeconfig saved by an older DockZ names the VM IP.
        let old = k3s.replacingOccurrences(of: "127.0.0.1", with: "192.168.64.9")
        expectEqual(KubeconfigLocalForward.rewrite(old, localPort: 51234), rewritten,
                    "kubeconfig: one fetched with the VM IP is moved to the local forward")
    }

    /// Bytes go client → forwarder → pinned upstream (lo0 here) → echo and back.
    private static func pinnedConnectAndForward() {
        guard case .success(let echo) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_STREAM),
              let echoPort = localPort(echo) else { return expect(false, "kubectl forward: echo server") }
        let echoSource = DispatchSource.makeReadSource(fileDescriptor: echo, queue: .global())
        echoSource.setEventHandler {
            let peer = accept(echo, nil, nil)
            guard peer >= 0 else { return }
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 256)
                _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) & ~O_NONBLOCK)
                let count = read(peer, &buffer, buffer.count)
                if count > 0 { _ = write(peer, Array("echo:".utf8) + buffer[0..<count], count + 5) }
                close(peer)
            }
        }
        echoSource.setCancelHandler { close(echo) }
        echoSource.resume()
        defer { echoSource.cancel() }

        let loopback = if_nametoindex("lo0")
        expect(PinnedTCPConnect.connect(ip: "127.0.0.1", port: echoPort, interfaceIndex: loopback, timeout: 2)
                .map { close($0); return true } ?? false,
               "pinned connect: reaches the target over the given interface")

        guard let localPort = MachineAPIForwarder.freeLocalPort(),
              let forwarder = try? MachineAPIForwarder(localPort: localPort, guestIP: "127.0.0.1", upstream: {
                  PinnedTCPConnect.connect(ip: $0, port: echoPort, interfaceIndex: loopback, timeout: 2)
              }) else { return expect(false, "kubectl forward: listens on a free loopback port") }
        defer { forwarder.stop() }

        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(client) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = localPort.bigEndian
        target.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        _ = write(client, "ping", 4)
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = connected == 0 ? read(client, &buffer, buffer.count) : -1
        expectEqual(count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : "<no reply>", "echo:ping",
                    "kubectl forward: localhost port relays to the machine and back")
    }

    private static func localPort(_ fd: Int32) -> UInt16? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return ok == 0 ? UInt16(bigEndian: address.sin_port) : nil
    }
}
