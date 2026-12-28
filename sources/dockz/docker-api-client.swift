import Foundation
import Virtualization

/// Minimal Docker Engine API client speaking HTTP/1.1 over one fresh byte
/// stream per call — vsock to the local VM, or SSH / TLS / unix socket to any
/// other engine (see `DockerEndpoint`).
final class DockerAPIClient {
    typealias VsockConnect = (UInt32, @escaping (Result<VZVirtioSocketConnection, Error>) -> Void) -> Void

    let endpoint: DockerEndpoint

    init(endpoint: DockerEndpoint) {
        self.endpoint = endpoint
    }

    func ping(completion: @escaping (Bool) -> Void) {
        get("/_ping") { result in
            completion((try? result.get())?.status == 200)
        }
    }

    /// One published port: where the Mac listens, and the address inside the
    /// guest that the port is actually bound to (what the relay must dial).
    struct PortBinding: Equatable {
        let listenAddress: String
        let guestAddress: String
    }

    /// Published host ports of all running containers, of one protocol.
    typealias PortBindings = [UInt16: PortBinding]

    struct EngineContainers {
        let all: [ContainerSummary]
        let tcp: PortBindings
        let udp: PortBindings
    }

    /// Every container and the ports they publish, nil when the engine did
    /// not answer: that must not close the ports of containers that run.
    func containersWithPorts(completion: @escaping (EngineContainers?) -> Void) {
        listJSON("/containers/json?all=true") { list in
            guard let list else { return completion(nil) }
            let bindings = Self.publishedPortBindings(list)
            completion(.init(all: list.compactMap(ContainerSummary.init), tcp: bindings.tcp, udp: bindings.udp))
        }
    }

    /// Mirrors docker's own semantics: `-p 8080:80` publishes on every
    /// interface (0.0.0.0), `-p 127.0.0.1:8080:80` on loopback only. Docker
    /// lists the same port once per address family ("0.0.0.0" and "::"); any
    /// wildcard entry wins over a loopback one for the same port. On the guest
    /// side, IPv4 loopback wins: it answers for every IPv4 wildcard publish.
    static func publishedPortBindings(_ containers: [[String: Any]]) -> (tcp: PortBindings, udp: PortBindings) {
        var tcp: PortBindings = [:]
        var udp: PortBindings = [:]
        for container in containers {
            for entry in container["Ports"] as? [[String: Any]] ?? [] {
                guard let publicPort = entry["PublicPort"] as? Int,
                      let port = UInt16(exactly: publicPort) else { continue }
                let hostIP = entry["IP"] as? String ?? ""
                let isUDP = (entry["Type"] as? String) == "udp"
                let existing = isUDP ? udp[port] : tcp[port]
                let listen = existing?.listenAddress == wildcardAddress ? wildcardAddress : listenAddress(forDockerHostIP: hostIP)
                let candidate = guestDialAddress(forDockerHostIP: hostIP)
                let guest = existing?.guestAddress == loopbackAddress ? loopbackAddress
                    : (candidate == loopbackAddress ? candidate : existing?.guestAddress ?? candidate)
                let chosen = PortBinding(listenAddress: listen, guestAddress: guest)
                if isUDP { udp[port] = chosen } else { tcp[port] = chosen }
            }
        }
        return (tcp, udp)
    }

    static let wildcardAddress = "0.0.0.0"
    static let loopbackAddress = "127.0.0.1"

    /// Loopback stays loopback; everything else (wildcard, IPv6 wildcard, or a
    /// specific guest-side address that has no meaning on the Mac) listens on
    /// all interfaces, like `docker run -p` does by default.
    static func listenAddress(forDockerHostIP ip: String) -> String {
        switch ip {
        case "127.0.0.1", "::1": return loopbackAddress
        default: return wildcardAddress
        }
    }

    /// Where, inside the guest, a connection to this publish must go. A
    /// wildcard publish answers on the guest's loopback of its family. A
    /// specific address (e.g. `-p 192.168.64.5:8080:80`) only on itself.
    static func guestDialAddress(forDockerHostIP ip: String) -> String {
        switch ip {
        case "", "0.0.0.0", "127.0.0.1": return loopbackAddress
        case "::", "::1": return "::1"
        default: return ip
        }
    }

    /// Opens the /events stream. `onActivity` fires for every event payload —
    /// callers re-list containers instead of parsing individual events.
    func streamEvents(onActivity: @escaping () -> Void, onClose: @escaping () -> Void) {
        openStream { result in
            guard case .success(let connection) = result else {
                onClose()
                return
            }
            RawHTTPCall(stream: connection).stream(
                path: "/events",
                onBodyData: { _ in onActivity() },
                onClose: onClose
            )
        }
    }

    private func get(_ path: String, completion: @escaping (Result<RawHTTPCall.Response, Error>) -> Void) {
        openStream { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let connection):
                RawHTTPCall(stream: connection).get(path: path, completion: completion)
            }
        }
    }

    /// Opens a fresh vsock connection to dockerd (one connection per request).
    func openStream(_ completion: @escaping (Result<DockerByteStream, Error>) -> Void) {
        endpoint.open(completion)
    }
}
