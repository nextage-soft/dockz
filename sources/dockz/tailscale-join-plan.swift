import Foundation

/// What the VM should do for the containers joined to Tailscale. Pure logic:
/// the sync feeds it what Docker and the VM report and applies only what
/// differs.
///
/// Inbound: the VM is one node on the tailnet, "dockz-<Mac>". Each joined
/// container port gets a port on that node (`tailscale serve --tcp`), the
/// container's own port when it is free, otherwise a spare one from 20000.
/// A port once given is kept (remembered in extensions.json), so the URL a
/// team bookmarked keeps working after the container or the VM restarts.
///
/// A node port is never one Docker publishes in the VM: Docker's DNAT for a
/// published port takes the connection before serve sees it.
///
/// Outbound: the fence lets only the joined containers' addresses out
/// through tailscale0 ("host" for a joined host-network container), and lets
/// in only the node ports serve listens on ("tcp/<port>").
enum TailscaleJoinPlan {
    static let firstSparePort = 20000

    struct Forward: Equatable, Hashable {
        let nodePort: Int
        let key: String
        let containerName: String
        let containerPort: Int
        /// "172.17.0.2:80", what serve connects to.
        let destination: String
    }

    struct Result: Equatable {
        var forwards: [Forward]
        /// join key → container port (as text, for JSON) → node port.
        var assignments: [String: [String: Int]]
        /// Arguments for dockz-ext-fence after the interface.
        var fence: [String]
    }

    static func make(targets: [ExtensionJoinModel.Target], containers: [ContainerSummary],
                     previous: [String: [String: Int]]) -> Result {
        let byID = Dictionary(containers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        struct Wanted { let key: String; let name: String; let port: Int; let address: String }
        var wanted: [Wanted] = []
        var addresses = Set<String>()
        var hostNetwork = false
        for target in targets {
            guard let container = byID[target.containerID], let address = container.addressInVM else { continue }
            if container.networkMode == "host" {
                hostNetwork = true
            } else {
                addresses.formUnion(container.networkIPv4Addresses)
            }
            let ports = target.ports ?? container.privateTCPPorts
            for port in Set(ports).sorted() where (1...65535).contains(port) {
                wanted.append(Wanted(key: target.key, name: container.name, port: port, address: address))
            }
        }

        var assignments = previous
        // Published in the VM by any container: Docker owns those ports.
        let reserved = Set(containers.filter(\.isRunning).flatMap(\.publicTCPPorts))
        var used = reserved
        var chosen: [Int: Int] = [:] // index in wanted → node port
        // Ports given before first, so nobody loses theirs to a newcomer.
        for (index, item) in wanted.enumerated() {
            if let port = previous[item.key]?[String(item.port)], (1...65535).contains(port), !used.contains(port) {
                chosen[index] = port
                used.insert(port)
            }
        }
        var spare = firstSparePort
        for (index, item) in wanted.enumerated() where chosen[index] == nil {
            var port = item.port
            if used.contains(port) {
                while used.contains(spare) { spare += 1 }
                port = spare
            }
            chosen[index] = port
            used.insert(port)
        }

        var forwards: [Forward] = []
        var current: [String: [String: Int]] = [:]
        for (index, item) in wanted.enumerated() {
            guard let port = chosen[index] else { continue }
            forwards.append(Forward(nodePort: port, key: item.key, containerName: item.name,
                                    containerPort: item.port, destination: "\(item.address):\(item.port)"))
            current[item.key, default: [:]][String(item.port)] = port
        }
        // Joined containers that run now get exactly what they use. Stopped
        // ones keep theirs, to get the same ports back when they start.
        for (key, ports) in current { assignments[key] = ports }

        var fence = addresses.sorted()
        if hostNetwork { fence.insert("host", at: 0) }
        fence += Set(forwards.map(\.nodePort)).sorted().map { "tcp/\($0)" }
        return Result(forwards: forwards.sorted { $0.nodePort < $1.nodePort },
                      assignments: assignments, fence: fence)
    }

    /// What to change in the VM.
    struct Changes: Equatable {
        var stop: [Int] = []
        var start: [Forward] = []
        /// nil when the fence is already right.
        var fence: [String]?

        var isEmpty: Bool { stop.isEmpty && start.isEmpty && fence == nil }
    }

    /// `serving`: node port → destination, from `tailscale serve status`.
    /// `fence`: the list the guest applied last, nil when it never did.
    /// Serve needs a signed-in node: until then only the fence is kept.
    static func changes(wanted: Result, serving: [Int: String], fence: [String]?,
                        signedIn: Bool) -> Changes {
        var changes = Changes()
        if signedIn {
            let want = Dictionary(wanted.forwards.map { ($0.nodePort, $0) }, uniquingKeysWith: { first, _ in first })
            changes.stop = serving.keys.filter { want[$0]?.destination != serving[$0] }.sorted()
            changes.start = wanted.forwards.filter { serving[$0.nodePort] != $0.destination }
        }
        if fence != wanted.fence { changes.fence = wanted.fence }
        return changes
    }
}
