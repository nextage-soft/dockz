import CryptoKit
import Foundation

/// Quick mode: no Cloudflare account. Each public container port gets a
/// random https://<words>.trycloudflare.com address from a `cloudflared
/// tunnel --url` process in the VM.
///
/// Getting an address is slow: trycloudflare takes ~5 s to hand one out and
/// its DNS record shows up seconds later (measured 2026-12-21), long enough
/// for a user to give up. So every tunnel points at a relay port on the VM's
/// loopback, never at a container, and a separate socat relay maps that port
/// to the container. That gives two things:
/// - a warm spare: one tunnel with no container, its address already
///   resolving, is kept ready, and a join only starts a relay (milliseconds)
/// - a stable address: a container that gets a new IP only moves its relay,
///   the tunnel and its address stay.
/// A tunnel plus its relay port is a "slot" (cloudflare-quick-slots.swift).
/// Everything lives on tmpfs, so a VM boot starts clean.
enum CloudflareQuickTunnels {
    /// Where the scripts keep their files, and the loopback ports relays
    /// may use. A parameter so the live test (cloudflare-quick-live-test.swift)
    /// runs beside the app's own slots without the app's sync seeing,
    /// reusing or stopping them.
    struct Layout: Equatable {
        let directory: String
        let relayPorts: ClosedRange<Int>

        /// 20300-20399: above Tailscale's spare node ports (20000 up, far
        /// fewer in use) and below Linux's ephemeral range (32768 up).
        /// Ports something else listens on are skipped (see Listing.listening).
        static let app = Layout(directory: "\(CloudflareExtension.runDirectory)/quick", relayPorts: 20300...20399)

        /// The directory goes into shell lines quoted, and is checked here
        /// too: absolute, plain characters, no "..". Relay ports stay out
        /// of the privileged range.
        var isSafe: Bool {
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-")
            return directory.hasPrefix("/") && directory.count > 1 && directory.allSatisfy(allowed.contains)
                && !directory.contains("..") && relayPorts.lowerBound >= 1024 && relayPorts.upperBound <= 65535
        }
    }

    /// One container port the sync wants public.
    struct Tunnel: Equatable {
        /// Stable id of the join key and port, also what a slot's
        /// `.assigned` file holds (hex, so it is safe in shell lines and in
        /// the space separated list, whatever the key holds).
        let name: String
        let key: String
        let port: Int
        /// http(s)://<container address>:<port>
        let service: String

        init(key: String, port: Int, service: String) {
            self.name = CloudflareQuickTunnels.name(key: key, port: port)
            self.key = key
            self.port = port
            self.service = service
        }

        var isHTTPS: Bool { service.hasPrefix("https://") }

        /// <container address>:<port>, where the relay connects.
        var relayTarget: String {
            String(service.dropFirst(isHTTPS ? 8 : 7))
        }
    }

    /// Id of a join key and port: the same across app launches (a SHA-256
    /// prefix, not Swift's per-process seeded hash), and only lowercase
    /// hex, whatever the key holds.
    static func name(key: String, port: Int) -> String {
        let digest = SHA256.hash(data: Data("\(key)\n\(port)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A new slot's name: random, never derived from what it serves, so a
    /// slot (and the address it holds) is never handed to another container.
    static func newSlotName() -> String {
        String(UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(16))
    }

    static func isHexName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32 && name.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    static func wanted(_ served: [CloudflareRoutePlan.Served]) -> [Tunnel] {
        served.map { Tunnel(key: $0.key, port: $0.port, service: $0.service) }.filter(isSafe)
    }

    /// Name and service go into shell lines: checked here, quoted there.
    static func isSafe(_ tunnel: Tunnel) -> Bool {
        guard isHexName(tunnel.name) else { return false }
        let rest: Substring
        if tunnel.service.hasPrefix("https://") { rest = tunnel.service.dropFirst(8) }
        else if tunnel.service.hasPrefix("http://") { rest = tunnel.service.dropFirst(7) }
        else { return false }
        return isSafeHostPort(String(rest))
    }

    /// <IPv4>:<port>, nothing else.
    static func isSafeHostPort(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port), String(port) == parts[1]
        else { return false }
        return VMNetworkInterface.parseIPv4(String(parts[0])) != nil
    }

    /// The first https://<label>.trycloudflare.com in cloudflared's output.
    /// api.trycloudflare.com is where cloudflared asks for the address, not
    /// the address.
    static func url(in text: String) -> String? {
        let suffix = ".trycloudflare.com"
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-.")
        var rest = Substring(text)
        while let start = rest.range(of: "https://") {
            let host = rest[start.upperBound...].prefix { allowed.contains($0) }
            rest = rest[start.upperBound...]
            guard host.hasSuffix(suffix) else { continue }
            let label = host.dropLast(suffix.count)
            if !label.isEmpty, !label.contains("."), label != "api", !label.hasPrefix("-") {
                return "https://\(host)"
            }
        }
        return nil
    }
}
