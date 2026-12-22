import Foundation

/// A public address of one container port: <label>.<zone>. Kept in
/// extensions.json per join key and port, so the URL stays the same when
/// the container is recreated or restarted.
struct PublicRoute: Codable, Equatable {
    var label: String
}

/// What a container port speaks, as probed from the VM. Cloudflare Tunnel
/// public hostnames carry HTTP only, so only these ports are offered.
enum PortScheme: String, Equatable {
    case http, https, none
}

/// Pure planning for Cloudflare Tunnel: which hostname serves which
/// container port, the tunnel's ingress and the DNS records to add and
/// remove. The network side only applies what this returns.
enum CloudflareRoutePlan {
    struct IngressRule: Equatable {
        let hostname: String
        let service: String
        /// The container serves HTTPS with its own (often self-signed)
        /// certificate. Visitors still get Cloudflare's certificate.
        let noTLSVerify: Bool
    }

    /// One container port to serve, whatever the mode: Account mode makes
    /// an ingress rule of it, Quick mode a process of its own.
    struct Served: Equatable {
        let key: String
        let port: Int
        let service: String
    }

    struct Plan: Equatable {
        var ingress: [IngressRule] = []
        var served: [Served] = []
        /// join key → container port → route, every route given so far.
        var routes: [String: [String: PublicRoute]] = [:]
        /// Ports whose scheme is not known yet: probe them, plan again.
        var probe: [Probe] = []
    }

    struct Probe: Hashable {
        let containerID: String
        let address: String
        let port: Int
    }

    /// `targets` come from ExtensionJoinModel. A target with no port list is
    /// the default for public sharing: the lowest port that speaks HTTP
    /// (user's choice 2026-12-21: one port unless they pick more).
    /// `schemes`: containerID → port → probed scheme.
    static func make(targets: [ExtensionJoinModel.Target], containers: [ContainerSummary],
                     previous: [String: [String: PublicRoute]], schemes: [String: [Int: PortScheme]],
                     zone: String) -> Plan {
        var plan = Plan(routes: previous)
        var used = Set(previous.values.flatMap(\.values).map(\.label))
        let byID = Dictionary(containers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for target in targets {
            guard let container = byID[target.containerID], container.isRunning,
                  let address = container.addressInVM else { continue }
            let known = schemes[container.id] ?? [:]
            let unknown = { (ports: [Int]) in
                ports.filter { known[$0] == nil }.map { Probe(containerID: container.id, address: address, port: $0) }
            }
            let ports: [Int]
            if let chosen = target.ports {
                ports = chosen
                plan.probe += unknown(chosen)
            } else {
                let declared = container.privateTCPPorts.sorted()
                let pending = unknown(declared)
                guard pending.isEmpty else {
                    plan.probe += pending
                    continue
                }
                ports = declared.first { known[$0] == .http || known[$0] == .https }.map { [$0] } ?? []
            }
            for port in ports {
                var forKey = plan.routes[target.key] ?? [:]
                let route = forKey[String(port)] ?? {
                    let base = dnsLabel(container.name)
                    let label = unique(forKey.isEmpty ? base : "\(base)-\(port)", used: used)
                    used.insert(label)
                    return PublicRoute(label: label)
                }()
                forKey[String(port)] = route
                plan.routes[target.key] = forKey
                let https = known[port] == .https
                let service = "\(https ? "https" : "http")://\(address):\(port)"
                plan.served.append(Served(key: target.key, port: port, service: service))
                plan.ingress.append(IngressRule(hostname: "\(route.label).\(zone)", service: service,
                                                noTLSVerify: https))
            }
        }
        plan.ingress.sort { $0.hostname < $1.hostname }
        plan.served.sort { ($0.key, $0.port) < ($1.key, $1.port) }
        plan.probe = Array(Set(plan.probe)).sorted { ($0.address, $0.port) < ($1.address, $1.port) }
        return plan
    }

    /// DNS records to add and the ids of DockZ's records to delete.
    static func dnsChanges(ingress: [IngressRule], existing: [CloudflareAPIClient.DNSRecord])
        -> (create: [String], delete: [CloudflareAPIClient.DNSRecord]) {
        let wanted = Set(ingress.map(\.hostname))
        let have = Set(existing.map(\.name))
        return (wanted.subtracting(have).sorted(), existing.filter { !wanted.contains($0.name) })
    }

    /// Hostnames routed in an apply: a name whose route failed is not DockZ's.
    static func routed(_ ingress: [IngressRule], errors: [String: String]) -> [String] {
        ingress.map(\.hostname).filter { errors[$0] == nil }
    }

    /// When the sign-in may not list DNS records: DockZ's own routed names
    /// that are no longer wanted are the records left behind.
    static func unusedRouted(_ routed: [String], wanted: Set<String>) -> [String] {
        routed.filter { !wanted.contains($0) }.sorted()
    }

    /// Records DockZ wanted gone but could not delete, to list on the card:
    /// those left before and those not deleted now, minus any name served
    /// again (its route makes the record DockZ's own once more).
    static func recordsLeft(before: [String], notDeleted: [String], wanted: [String]) -> [String] {
        Set(before + notDeleted).subtracting(wanted).sorted()
    }

    /// One DNS label: lowercase letters, digits and inner dashes, at most 63.
    static func dnsLabel(_ name: String) -> String {
        var label = ""
        for character in name.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                label.append(character)
            } else if !label.hasSuffix("-") {
                label.append("-")
            }
        }
        label = String(label.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(63))
        label = label.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return label.isEmpty ? "app" : label
    }

    static func isValidLabel(_ label: String) -> Bool {
        !label.isEmpty && dnsLabel(label) == label
    }

    private static func unique(_ label: String, used: Set<String>) -> String {
        guard used.contains(label) else { return label }
        var number = 2
        while true {
            let suffix = "-\(number)"
            let candidate = String(label.prefix(63 - suffix.count)) + suffix
            if !used.contains(candidate) { return candidate }
            number += 1
        }
    }
}
