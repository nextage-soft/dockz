import Foundation

/// What one join pass changes in the VM's Quick slots. Pure: the sync
/// (cloudflare-quick-tunnel-sync.swift) lists, plans here, then runs the
/// scripts (cloudflare-quick-slot-scripts.swift).
extension CloudflareQuickTunnels {
    /// Start-time key of the spare in CloudflareState.quickStartedAt. Not hex,
    /// so it never equals a Tunnel.name.
    static let spareKey = "spare"

    /// A relay to (re)start: slot `slot` forwards `relayPort` to `tunnel`.
    struct Relay: Equatable {
        let slot: String
        let relayPort: Int
        let tunnel: Tunnel
    }

    /// A tunnel to start: assigned to `tunnel` (with its relay), or the
    /// spare when nil.
    struct NewSlot: Equatable {
        let name: String
        let relayPort: Int
        let tunnel: Tunnel?
        var https: Bool { tunnel?.isHTTPS ?? false }
    }

    struct Plan: Equatable {
        /// Slots whose tunnel and relay stop and whose files go.
        var stop: [String] = []
        /// Pidfiles of no slot, stopped.
        var orphans: [String] = []
        /// Held slots (see `held`) whose relay stops, their tunnel kept.
        var stopRelays: [String] = []
        /// The container moved, or its relay died: only the relay restarts,
        /// the address stays.
        var relays: [Relay] = []
        /// The spare taken by a join: its relay starts.
        var assign: [Relay] = []
        var start: [NewSlot] = []
        /// join key → port → address, for slots that serve as wanted.
        var urls: [String: [Int: String]] = [:]
        /// The spare's address while it waits to be taken: checked like
        /// the shown ones, so it is known to resolve before a join gets it.
        var spareURL: String?
        var startedAt: [String: Date] = [:]
        /// A start waits because every relay port is in use.
        var outOfPorts = false

        var isEmpty: Bool {
            stop.isEmpty && orphans.isEmpty && stopRelays.isEmpty && relays.isEmpty && assign.isEmpty && start.isEmpty
        }
    }

    /// Tunnel names of ports still joined whose container serves nothing
    /// right now: stopped, being recreated (`docker restart`, `compose up`),
    /// no IP or scheme yet. Their slots are held so the address survives.
    /// A key that serves some ports is up: its other ports were deselected.
    /// `routes` keeps every port a key was served on (cleared on leave).
    static func held(joinedKeys: Set<String>, selections: [String: ExtensionJoinModel.Selection],
                     routes: [String: [String: PublicRoute]], served: [CloudflareRoutePlan.Served]) -> Set<String> {
        let up = Set(served.map(\.key))
        var names: Set<String> = []
        for key in joinedKeys.subtracting(up) {
            let chosen = selections[key]?.ports.map(Set.init)
            for port in (routes[key] ?? [:]).keys.compactMap(Int.init) where chosen?.contains(port) ?? true {
                names.insert(name(key: key, port: port))
            }
        }
        return names
    }

    /// The rules, in order:
    /// - a slot of a port that is joined but down is held: its tunnel and
    ///   address stay, its relay stops (Docker gives a freed IP to the next
    ///   container, which must not be reached through this address)
    /// - a slot serving what is no longer joined stops (tunnel and relay)
    /// - a slot whose tunnel died stops, its port gets a new slot (new address)
    /// - a slot whose scheme no longer fits (http↔https) stops, same
    /// - a slot whose container moved, or whose relay died, restarts the relay only
    /// - a slot is never given to another port: its address may be held by
    ///   someone who must not reach a different container
    /// - one spare is kept: unassigned, http, alive, no relay. Others stop.
    /// - an http port with no slot takes the spare once its address resolves,
    ///   any other gets a fresh slot (https adds --no-tls-verify)
    /// - a start that follows a process dying on its own waits `wait` since
    ///   the last one (trycloudflare limits new addresses). A stop on
    ///   purpose (leave, spare taken) does not make the next start wait.
    static func plan(wanted: [Tunnel], held: Set<String> = [], listing: Listing, resolved: Set<String>,
                     startedAt: [String: Date], now: Date, wait: TimeInterval, layout: Layout = .app,
                     newName: () -> String = newSlotName) -> Plan {
        var plan = Plan()
        var times = startedAt
        let byName = Dictionary(wanted.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        plan.orphans = listing.orphans

        // Best first, so a duplicate (two slots for one port) keeps the one
        // whose address is furthest along.
        func rank(_ slot: Slot) -> Int {
            (slot.alive ? 4 : 0) + (slot.url.map(resolved.contains) == true ? 2 : 0) + (slot.url != nil ? 1 : 0)
        }
        let ordered = listing.slots.sorted { a, b in
            rank(a.value) != rank(b.value) ? rank(a.value) > rank(b.value) : a.key < b.key
        }

        var served: Set<String> = []
        var spare: (name: String, slot: Slot)?
        for (name, slot) in ordered {
            guard let assigned = slot.assigned else {
                // The spare: one, clean. A relay on it means it served
                // someone, so it is never handed out again.
                if !slot.alive || slot.https || slot.relayAlive || spare != nil {
                    plan.stop.append(name)
                } else {
                    spare = (name, slot)
                }
                continue
            }
            guard let tunnel = byName[assigned] else {
                if held.contains(assigned), slot.alive, !served.contains(assigned) {
                    served.insert(assigned)
                    if slot.relayAlive || slot.relayTarget != nil { plan.stopRelays.append(name) }
                    continue
                }
                plan.stop.append(name)
                if slot.alive { times[assigned] = nil }
                continue
            }
            if !slot.alive || served.contains(assigned) {
                plan.stop.append(name)
                continue
            }
            if slot.https != tunnel.isHTTPS {
                plan.stop.append(name)
                times[assigned] = nil
                continue
            }
            served.insert(assigned)
            if !slot.relayAlive || slot.relayTarget != tunnel.relayTarget {
                plan.relays.append(Relay(slot: name, relayPort: slot.relayPort, tunnel: tunnel))
            }
            if let url = slot.url { plan.urls[tunnel.key, default: [:]][tunnel.port] = url }
        }

        // Ports of every listed slot stay taken this pass, the stopped ones
        // too: their relay may still be letting go of it.
        var taken = Set(listing.slots.values.map(\.relayPort)).union(listing.listening)
        func nextPort() -> Int? {
            guard let port = layout.relayPorts.first(where: { !taken.contains($0) }) else {
                plan.outOfPorts = true
                return nil
            }
            taken.insert(port)
            return port
        }
        func due(_ key: String) -> Bool { now.timeIntervalSince(times[key] ?? .distantPast) > wait }

        var spareTaken = false
        var ready: (name: String, slot: Slot, url: String)?
        if let spare, let url = spare.slot.url, resolved.contains(url) { ready = (spare.name, spare.slot, url) }
        for tunnel in wanted.sorted(by: { $0.name < $1.name }) where !served.contains(tunnel.name) {
            served.insert(tunnel.name)
            if !tunnel.isHTTPS, !spareTaken, let (name, slot, url) = ready {
                spareTaken = true
                plan.assign.append(Relay(slot: name, relayPort: slot.relayPort, tunnel: tunnel))
                plan.urls[tunnel.key, default: [:]][tunnel.port] = url
                times[tunnel.name] = now
                times[spareKey] = nil
                continue
            }
            guard due(tunnel.name), let port = nextPort() else { continue }
            plan.start.append(NewSlot(name: newName(), relayPort: port, tunnel: tunnel))
            times[tunnel.name] = now
        }

        if spare == nil || spareTaken {
            if due(spareKey), let port = nextPort() {
                plan.start.append(NewSlot(name: newName(), relayPort: port, tunnel: nil))
                times[spareKey] = now
            }
        } else {
            plan.spareURL = spare?.slot.url
        }
        plan.stop.sort()
        plan.stopRelays.sort()
        // Start times of ports no longer wanted are not needed again.
        plan.startedAt = times.filter { byName[$0.key] != nil || $0.key == spareKey }
        return plan
    }
}
