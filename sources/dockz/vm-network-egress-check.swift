import Foundation

/// Decides whether a VM's NAT network (vmnet, `VZNATNetworkDeviceAttachment`)
/// still carries traffic to the outside world.
///
/// macOS picks the NAT's outbound interface when the VM network is created
/// and keeps it. On 2026-12-17 the Mac woke, its primary interface went
/// Wi-Fi → Ethernet → Wi-Fi lost its address within 90 s, and InternetSharing
/// chose an outbound interface again only when the VM restarted (log line
/// `mis_network_set_external_interface`). Containers lost the internet while
/// the Mac itself was fine, and a VM restart was the only cure.
///
/// The check compares both sides so a Mac that is simply offline is never
/// mistaken for a broken NAT: the guest and the Mac each try the same
/// destinations, by IP so DNS is not part of the verdict.
enum VMNetworkEgressCheck {
    /// Anycast resolvers that answer TCP 443 from anywhere. Two operators, so
    /// one of them blocking or having an outage is not a NAT failure.
    static let destinations: [(ip: String, port: UInt16)] = [("1.1.1.1", 443), ("8.8.8.8", 443)]
    static let timeoutSeconds = 3

    static let okMarker = "DOCKZ-EGRESS-OK"
    static let failMarker = "DOCKZ-EGRESS-FAIL"

    /// Guest script: the first destination that accepts a TCP connection wins.
    /// busybox `nc -w` exits 0 on connect and 1 on timeout (checked on the
    /// Docker VM, 2026-12-21). Present in every Alpine guest.
    static var script: String {
        let tries = destinations
            .map { "nc -w \(timeoutSeconds) \($0.ip) \($0.port) </dev/null >/dev/null 2>&1 && { echo \"\(okMarker) \($0.ip)\"; exit 0; }" }
            .joined(separator: "\n")
        return tries + "\necho \(failMarker)"
    }

    /// nil when the output carries neither marker (shell unreachable, garbled).
    static func parse(_ output: String) -> Bool? {
        for line in output.split(whereSeparator: \.isNewline) {
            let word = line.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)
            if word == okMarker { return true }
            if word == failMarker { return false }
        }
        return nil
    }

    enum Verdict: Equatable {
        /// Guest reaches the outside.
        case healthy
        /// Guest cannot, the Mac can: the VM's NAT is the broken part.
        case natBroken
        /// Neither can: the Mac is offline, nothing to repair on our side.
        case macOffline
        /// The guest shell did not answer; no verdict.
        case unknown
    }

    static func verdict(guestReachesOutside: Bool?, macReachesOutside: Bool) -> Verdict {
        switch guestReachesOutside {
        case true?: return .healthy
        case nil: return .unknown
        case false?: return macReachesOutside ? .natBroken : .macOffline
        }
    }

    /// Blocking: whether the Mac itself connects to any destination, through
    /// its normal routing (VPN and primary interface included).
    static func macReachesOutside() -> Bool {
        for destination in destinations {
            if let fd = PinnedTCPConnect.connect(ip: destination.ip, port: destination.port,
                                                 interfaceIndex: nil, timeout: TimeInterval(timeoutSeconds)) {
                close(fd)
                return true
            }
        }
        return false
    }

    /// Guest script after a re-attach: ask udhcpc for a renewal so the guest
    /// learns any new lease without waiting for it to expire. Harmless when
    /// nothing changed.
    static let renewLeaseScript = """
    for f in /var/run/udhcpc.*.pid; do [ -f "$f" ] && kill -USR1 "$(cat "$f")" 2>/dev/null; done
    echo DOCKZ-RENEWED
    """
}

/// Limits how often a VM's network is re-attached, so a destination that is
/// blocked for the VM alone (a firewall, a VPN rule) cannot cause a re-attach
/// loop. Pure, so the policy is unit-tested.
struct VMNetworkRepairPolicy {
    /// Re-attaches closer together than this are skipped.
    var minimumInterval: TimeInterval = 60
    /// After this many re-attaches that did not bring the guest back, stop
    /// until the Mac's network changes again.
    var maxFutileRepairs = 3

    private var lastRepairAt: TimeInterval?
    private(set) var futileRepairs = 0

    init() {}

    func allowsRepair(at now: TimeInterval) -> Bool {
        guard futileRepairs < maxFutileRepairs else { return false }
        guard let lastRepairAt else { return true }
        return now - lastRepairAt >= minimumInterval
    }

    mutating func recordRepair(at now: TimeInterval) {
        lastRepairAt = now
    }

    /// Outcome of the check that follows a re-attach.
    mutating func recordOutcome(recovered: Bool) {
        futileRepairs = recovered ? 0 : futileRepairs + 1
    }

    /// The Mac's network changed: a fresh chance, interval still applies.
    mutating func networkChanged() {
        futileRepairs = 0
    }
}
