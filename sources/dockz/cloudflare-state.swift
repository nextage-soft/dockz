import Foundation

/// What the Cloudflare card and the sync share. Published parts drive the UI.
@MainActor
final class CloudflareState: ObservableObject {
    @Published var busy: String?
    @Published var message: String?
    /// Live connections to Cloudflare, nil when cloudflared does not answer.
    @Published var readyConnections: Int?
    /// Hostname → why its DNS record could not be made.
    @Published var routeErrors: [String: String] = [:]
    /// containerID → port → scheme, with when it was probed.
    @Published private(set) var probed: [String: [Int: (scheme: PortScheme, at: Date)]] = [:]
    /// Quick mode: join key → container port → https://<random>.trycloudflare.com.
    /// In memory only: the addresses change whenever a tunnel restarts.
    @Published var quickURLs: [String: [Int: String]] = [:]
    /// The browser sign-in is waiting for the user.
    @Published var signingIn = false

    /// The sign-in's cert.pem, read from the VM when the API is needed.
    /// Memory only: its API token never goes to extensions.json, host.log
    /// or the Keychain.
    var cert: CloudflareExtension.OriginCert?

    var syncRunning = false
    var checkedAt = Date.distantPast
    var lastLog = ""
    /// When the sync last gave cloudflared its token, so a tunnel that does
    /// not come up is not asked about at Cloudflare every pass.
    var startedAt = Date.distantPast
    /// When applying routes last failed: a refusal that repeats (a sign-in
    /// without that permission) is asked again once a minute, not each pass.
    var applyFailedAt = Date.distantPast
    /// Quick port (Tunnel.name) or the spare (CloudflareQuickTunnels.spareKey)
    /// → when a tunnel was last started for it. trycloudflare.com limits how
    /// often addresses are handed out, so a tunnel that keeps dying is
    /// started again at most once a minute.
    var quickStartedAt: [String: Date] = [:]
    /// Quick addresses that resolve on public DNS, the spare's included
    /// (see cloudflare-quick-url-check.swift).
    var quickResolved: Set<String> = []
    /// Quick address → when it was first seen unresolved.
    var quickFirstSeen: [String: Date] = [:]
    var quickChecking = false

    // Browser sign-in polling.
    var signInTimer: Timer?
    var signInDeadline: Date?
    var signInPolling = false
    var openedLoginURL: String?

    /// A port that did not answer is asked again after this long: the app
    /// in it may still have been starting.
    static let reprobeAfter: TimeInterval = 60

    /// Everything read from the VM, gone with it. Its tmpfs too: Quick
    /// processes and the tunnel's token are made again at the next boot, so
    /// their "not more than once a minute" marks start over. `cert` and
    /// `routeErrors` are about Cloudflare and stay.
    func engineStopped() {
        readyConnections = nil
        probed = [:]
        startedAt = .distantPast
        forgetQuickTunnels()
    }

    func forgetQuickTunnels() {
        quickURLs = [:]
        quickResolved = []
        quickFirstSeen = [:]
        quickStartedAt = [:]
    }

    func schemes(now: Date = Date()) -> [String: [Int: PortScheme]] {
        probed.mapValues { ports in
            ports.compactMapValues { entry in
                entry.scheme == .none && now.timeIntervalSince(entry.at) > Self.reprobeAfter ? nil : entry.scheme
            }
        }
    }

    func record(_ results: [String: [Int: PortScheme]], keeping containers: Set<String>) {
        var next = probed.filter { containers.contains($0.key) }
        for (container, ports) in results {
            for (port, scheme) in ports { next[container, default: [:]][port] = (scheme, Date()) }
        }
        probed = next
    }

    /// Ports of a container that speak HTTP or HTTPS, as probed.
    func webPorts(of containerID: String) -> [Int] {
        (probed[containerID] ?? [:]).filter { $0.value.scheme != .none }.keys.sorted()
    }
}
