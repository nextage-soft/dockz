import Foundation

/// Quick slots, the pure parts: what a pass plans (warm spare, relays, no
/// recycling). Reading the VM's list and the shell lines' checks:
/// test-runner-cloudflare-quick-slot-scripts.swift.
/// The same lines under /bin/sh: test-runner-cloudflare-quick-under-shell.swift.
extension TestRunner {
    static func cloudflareQuickSlots() {
        cloudflareQuickSpare()
        cloudflareQuickJoinAndLeave()
        cloudflareQuickDeadAndDuplicate()
        cloudflareQuickHeldWhileDown()
        cloudflareQuickPorts()
        cloudflareQuickListParsing()
        cloudflareQuickScriptChecks()
    }

    typealias QuickSlot = CloudflareQuickTunnels.Slot

    static let quickWeb = CloudflareQuickTunnels.Tunnel(key: "container:web", port: 80, service: "http://172.17.0.2:80")
    static let quickAPI = CloudflareQuickTunnels.Tunnel(key: "container:api", port: 443,
                                                        service: "https://172.17.0.3:443")
    static let quickDocs = CloudflareQuickTunnels.Tunnel(key: "container:docs", port: 3000,
                                                         service: "http://172.17.0.4:3000")
    static let spareURL = "https://warm-spare-words.trycloudflare.com"

    /// Slot names handed out in order: 00000000000000a1, a2, …
    static func quickNames() -> () -> String {
        var next = 0xa0
        return {
            next += 1
            return String(format: "%016x", next)
        }
    }

    static func quickPlan(_ wanted: [CloudflareQuickTunnels.Tunnel], _ slots: [String: QuickSlot],
                          held: Set<String> = [], resolved: Set<String> = [spareURL], startedAt: [String: Date] = [:],
                          listening: Set<Int> = [], orphans: [String] = [],
                          now: Date = Date(timeIntervalSince1970: 1_000_000)) -> CloudflareQuickTunnels.Plan {
        CloudflareQuickTunnels.plan(wanted: wanted, held: held,
                                    listing: .init(slots: slots, orphans: orphans, listening: listening),
                                    resolved: resolved, startedAt: startedAt, now: now, wait: 60,
                                    newName: quickNames())
    }

    static func spareSlot(url: String? = spareURL, port: Int = 20300) -> QuickSlot {
        QuickSlot(alive: true, https: false, relayPort: port, assigned: nil, url: url)
    }

    static func servingSlot(_ tunnel: CloudflareQuickTunnels.Tunnel, port: Int, url: String,
                            target: String? = nil, relayAlive: Bool = true, alive: Bool = true) -> QuickSlot {
        QuickSlot(alive: alive, https: tunnel.isHTTPS, relayPort: port, assigned: tunnel.name,
                  relayAlive: relayAlive, relayTarget: target ?? tunnel.relayTarget, url: url)
    }

    private static func cloudflareQuickSpare() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let first = quickPlan([], [:])
        expectEqual(first.start, [.init(name: "00000000000000a1", relayPort: 20300, tunnel: nil)],
                    "quick spare: Quick mode on with nothing running starts one spare")
        expectEqual(first.startedAt[CloudflareQuickTunnels.spareKey], now, "quick spare: its start is timed")
        let waiting = quickPlan([], ["s1": spareSlot(url: nil)])
        expect(waiting.isEmpty && waiting.spareURL == nil, "quick spare: one spare starting, nothing to do")
        let unchecked = quickPlan([], ["s1": spareSlot(url: "https://new-words.trycloudflare.com")], resolved: [])
        expect(unchecked.isEmpty && unchecked.spareURL == "https://new-words.trycloudflare.com",
               "quick spare: its address goes to the DNS check before any join takes it")
        let extra = quickPlan([], ["0000000000000001": spareSlot(url: nil),
                                   "0000000000000002": spareSlot(port: 20301)])
        expect(extra.stop == ["0000000000000001"] && extra.start.isEmpty,
               "quick spare: one kept, the one whose address resolves")
        let used = quickPlan([], ["s1": QuickSlot(alive: true, https: false, relayPort: 20300, assigned: nil,
                                                 relayAlive: true, relayTarget: "172.17.0.2:80", url: spareURL)])
        expect(used.stop == ["s1"] && used.start.map(\.tunnel) == [nil],
               "quick spare: a spare with a relay served someone, never handed out: replaced")
        let dead = QuickSlot(alive: false, https: false, relayPort: 20300, assigned: nil)
        let dying = quickPlan([], ["s1": dead], startedAt: [CloudflareQuickTunnels.spareKey: now.addingTimeInterval(-5)])
        expect(dying.stop == ["s1"] && dying.start.isEmpty,
               "quick spare: one that keeps dying is started again at most once a minute")
        let later = quickPlan([], ["s1": dead], startedAt: [CloudflareQuickTunnels.spareKey: now.addingTimeInterval(-90)])
        expect(later.stop == ["s1"] && later.start.count == 1, "quick spare: and again after the wait")
    }

    private static func cloudflareQuickJoinAndLeave() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let join = quickPlan([quickWeb], ["s1": spareSlot()])
        expectEqual(join.assign, [.init(slot: "s1", relayPort: 20300, tunnel: quickWeb)],
                    "quick join: the warm spare goes to an http port, only its relay starts")
        expectEqual(join.urls, [quickWeb.key: [80: spareURL]], "quick join: its address shown at once")
        expectEqual(join.start, [.init(name: "00000000000000a1", relayPort: 20301, tunnel: nil)],
                    "quick join: a new spare starts in the same pass, on a free port")
        let soon = quickPlan([quickWeb], ["s1": spareSlot()],
                             startedAt: [CloudflareQuickTunnels.spareKey: now.addingTimeInterval(-5)])
        expect(soon.start.map(\.tunnel) == [nil] && soon.startedAt[CloudflareQuickTunnels.spareKey] == now
               && join.stop.isEmpty, "quick join: a spare taken does not make the next one wait")
        let cold = quickPlan([quickWeb], ["s1": spareSlot()], resolved: [])
        expect(cold.assign.isEmpty && cold.start == [.init(name: "00000000000000a1", relayPort: 20301, tunnel: quickWeb)],
               "quick join: a spare whose address does not resolve yet is not taken, a fresh slot starts")
        let https = quickPlan([quickAPI], ["s1": spareSlot()])
        expect(https.assign.isEmpty && https.start.map(\.tunnel) == [quickAPI] && https.start.first?.https == true,
               "quick join: https takes a fresh https slot, the http spare stays")
        let two = quickPlan([quickWeb, quickDocs], ["s1": spareSlot()])
        expect(two.assign.count == 1 && two.start.filter { $0.tunnel != nil }.count == 1
               && two.start.filter { $0.tunnel == nil }.count == 1,
               "quick join: one spare per pass, the other port gets a fresh slot, and a new spare starts")

        let moved = CloudflareQuickTunnels.Tunnel(key: quickWeb.key, port: 80, service: "http://172.17.0.9:80")
        let slots = ["s1": servingSlot(quickWeb, port: 20300, url: "https://web-words.trycloudflare.com"),
                     "s2": spareSlot(port: 20301)]
        let ipChange = quickPlan([moved], slots)
        expect(ipChange.relays == [.init(slot: "s1", relayPort: 20300, tunnel: moved)] && ipChange.stop.isEmpty
               && ipChange.start.isEmpty && ipChange.assign.isEmpty,
               "quick move: a new container address restarts the relay only")
        expectEqual(ipChange.urls, [quickWeb.key: [80: "https://web-words.trycloudflare.com"]],
                    "quick move: the address stays")
        var deadRelay = slots
        deadRelay["s1"]?.relayAlive = false
        expect(quickPlan([quickWeb], deadRelay).relays.map(\.slot) == ["s1"] && quickPlan([quickWeb], deadRelay).stop.isEmpty,
               "quick relay: a dead relay restarts, the tunnel stays")
        expect(quickPlan([quickWeb], slots).isEmpty, "quick plan: slots serving as wanted are left alone")

        let leave = quickPlan([], slots, startedAt: [quickWeb.name: now.addingTimeInterval(-5)])
        expect(leave.stop == ["s1"] && leave.start.isEmpty && leave.startedAt[quickWeb.name] == nil,
               "quick leave: tunnel and relay stop, its start forgotten")
        let swap = quickPlan([quickDocs], slots, resolved: [])
        let handedOut = Set(swap.assign.map(\.slot) + swap.relays.map(\.slot) + swap.start.map(\.name))
        expect(swap.stop == ["s1"] && !handedOut.contains("s1"),
               "quick leave: a slot that served one container is never given to another")
        let rejoin = quickPlan([quickWeb], ["s2": spareSlot(port: 20301)], startedAt: leave.startedAt)
        expect(rejoin.assign.map(\.tunnel) == [quickWeb], "quick leave: joining again takes the spare at once")
        let flip = CloudflareQuickTunnels.Tunnel(key: quickWeb.key, port: 80, service: "https://172.17.0.2:80")
        let flipped = quickPlan([flip], slots)
        expect(flipped.stop == ["s1"] && flipped.start.map(\.tunnel) == [flip],
               "quick scheme: a port that turned https gets a fresh https slot")
    }

    private static func cloudflareQuickDeadAndDuplicate() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let dead = ["s1": servingSlot(quickWeb, port: 20300, url: "https://web-words.trycloudflare.com", alive: false),
                    "s2": spareSlot(port: 20301)]
        let recent = quickPlan([quickWeb], dead, resolved: [], startedAt: [quickWeb.name: now.addingTimeInterval(-5)])
        expect(recent.stop == ["s1"] && recent.start.isEmpty && recent.urls.isEmpty,
               "quick dead: a tunnel that died waits a minute before a new slot (trycloudflare's limit)")
        let due = quickPlan([quickWeb], dead, resolved: [], startedAt: [quickWeb.name: now.addingTimeInterval(-90)])
        expect(due.stop == ["s1"] && due.start.map(\.tunnel) == [quickWeb] && due.start.first?.name != "s1",
               "quick dead: then a new slot, never the old one")
        let twice = ["0000000000000001": servingSlot(quickWeb, port: 20300, url: "https://a-words.trycloudflare.com"),
                     "0000000000000002": QuickSlot(alive: true, https: false, relayPort: 20302, assigned: quickWeb.name),
                     "s2": spareSlot(port: 20301)]
        let deduped = quickPlan([quickWeb], twice)
        expect(deduped.stop == ["0000000000000002"] && deduped.urls[quickWeb.key]?[80] == "https://a-words.trycloudflare.com",
               "quick duplicate: two slots for one port keep the one with an address")
        let orphans = quickPlan([], ["s2": spareSlot(port: 20301)], orphans: ["1a59e7fbd1e3cc6f.pid"])
        expectEqual(orphans.orphans, ["1a59e7fbd1e3cc6f.pid"], "quick orphans: an older DockZ's process is stopped")
    }

    private static func cloudflareQuickPorts() {
        let busy = quickPlan([quickAPI], ["s1": spareSlot(port: 20300)], listening: [20301, 20302])
        expectEqual(busy.start.map(\.relayPort), [20303], "quick ports: skips slots' ports and ports in use")
        let full = Dictionary(uniqueKeysWithValues: (20300...20399).map {
            (String(format: "%016x", $0), servingSlot(quickWeb, port: $0, url: "https://w.trycloudflare.com"))
        })
        let out = quickPlan([quickWeb, quickAPI], full)
        expect(out.outOfPorts && out.start.isEmpty, "quick ports: none left, nothing starts")
        let layout = CloudflareQuickTunnels.Layout(directory: "/run/x/quick-livetest", relayPorts: 20400...20401)
        let own = CloudflareQuickTunnels.plan(wanted: [], listing: .init(), resolved: [], startedAt: [:], now: Date(),
                                              wait: 60, layout: layout, newName: quickNames())
        expectEqual(own.start.map(\.relayPort), [20400], "quick ports: from the layout's own range")
    }

    private static func cloudflareQuickHeldWhileDown() {
        let url = "https://web-words.trycloudflare.com"
        let slots = ["s1": servingSlot(quickWeb, port: 20300, url: url), "s2": spareSlot(port: 20301)]
        // `docker restart` or `compose up`: joined, nothing served for a moment.
        let down = quickPlan([], slots, held: [quickWeb.name])
        expect(down.stopRelays == ["s1"] && down.stop.isEmpty && down.start.isEmpty && down.assign.isEmpty,
               "quick held: a joined container that is down keeps its tunnel, its relay stops")
        var waiting = slots
        waiting["s1"]?.relayAlive = false
        waiting["s1"]?.relayTarget = nil
        expect(quickPlan([], waiting, held: [quickWeb.name]).isEmpty, "quick held: nothing more while it stays down")
        let moved = CloudflareQuickTunnels.Tunnel(key: quickWeb.key, port: 80, service: "http://172.17.0.9:80")
        let back = quickPlan([moved], waiting)
        expect(back.relays == [.init(slot: "s1", relayPort: 20300, tunnel: moved)] && back.stop.isEmpty
               && back.start.isEmpty && back.urls == [quickWeb.key: [80: url]],
               "quick held: back with a new IP, only a relay starts and the address is the same")
        expect(quickPlan([], waiting).stop == ["s1"], "quick held: a leave while down stops the tunnel too")
        var dead = waiting
        dead["s1"]?.alive = false
        expect(quickPlan([], dead, held: [quickWeb.name]).stop == ["s1"]
               && quickPlan([], dead, held: [quickWeb.name]).start.isEmpty,
               "quick held: a tunnel that dies while down is not started again until the port is served")

        let routes = ["container:web": ["80": PublicRoute(label: "web"), "443": PublicRoute(label: "web-443")],
                      "container:api": ["443": PublicRoute(label: "api")],
                      "container:old": ["80": PublicRoute(label: "old")]]
        let served = [CloudflareRoutePlan.Served(key: "container:api", port: 443, service: quickAPI.service)]
        let held = CloudflareQuickTunnels.held(joinedKeys: ["container:web", "container:api"],
                                               selections: ["container:web": .init(ports: [80])],
                                               routes: routes, served: served)
        expectEqual(held, [CloudflareQuickTunnels.name(key: "container:web", port: 80)],
                    "quick held: ports of joined keys serving nothing, as selected, not keys that are up or left")
        let web = joinedContainer("web", ip: nil, ports: [80])
        let labelled = ContainerSummary(dict: [
            "Id": "lab-id", "Names": ["/lab"], "Image": "x", "ImageID": "sha256:x", "State": "exited", "Status": "",
            "Labels": [ExtensionJoinModel.label(for: CloudflareExtension.id): "Join"], "Created": 0, "Ports": [],
        ])!
        expectEqual(ExtensionJoinModel.joinedKeys(extensionID: CloudflareExtension.id, containers: [web, labelled],
                                                  selections: ["container:gone": .init(ports: nil)],
                                                  images: ["sha256:x": [:]]),
                    ["container:gone", ExtensionJoinModel.key(for: labelled)],
                    "joined keys: selections and labelled containers, running or not")
    }
}
