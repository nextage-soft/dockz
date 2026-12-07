import Foundation

/// Finds the Mac interface that sits on the VM's NAT network (bridge100 on
/// most Macs), so traffic to the guest can be pinned to it with IP_BOUND_IF.
/// Pinning uses that interface's own scoped route, which survives when a VPN
/// client or a network change deletes the global 192.168.64.0/24 route.
enum VMNetworkInterface {
    struct Candidate: Equatable {
        let name: String
        let address: UInt32   // IPv4, host byte order
        let netmask: UInt32   // host byte order
    }

    /// Name and index of the interface whose IPv4 subnet holds `guestIP`.
    static func hostInterface(forGuestIP guestIP: String) -> (name: String, index: UInt32)? {
        guard let guest = parseIPv4(guestIP),
              let name = interfaceName(containing: guest, among: ipv4Interfaces()) else { return nil }
        let index = if_nametoindex(name)
        return index == 0 ? nil : (name, index)
    }

    /// Pure lookup, unit-tested: the first candidate on the guest's subnet,
    /// skipping loopback-sized and host-only (/32) entries.
    static func interfaceName(containing guest: UInt32, among candidates: [Candidate]) -> String? {
        candidates.first { candidate in
            candidate.netmask != 0 && candidate.netmask != .max
                && candidate.address != guest
                && candidate.address & candidate.netmask == guest & candidate.netmask
        }?.name
    }

    static func parseIPv4(_ text: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, text, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func ipv4Interfaces() -> [Candidate] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [Candidate] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = entry.pointee.ifa_netmask else { continue }
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            result.append(Candidate(name: String(cString: entry.pointee.ifa_name),
                                    address: UInt32(bigEndian: address),
                                    netmask: UInt32(bigEndian: netmask)))
        }
        return result
    }
}
