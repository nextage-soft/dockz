import Foundation

/// Quick slots under /bin/sh with the fake cloudflared and socat of
/// FakeGuest (test-runner-cloudflare-guest-processes.swift): a spare, a
/// join that only starts a relay, a relay moved under the same tunnel, a
/// leave, an older DockZ's process, and stopping everything.
extension TestRunner {
    static func cloudflareQuickUnderShell() {
        let guest = FakeGuest("cf-quick")
        var pids: [pid_t?] = []
        defer {
            for case let pid? in pids { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: guest.root)
        }
        let dir = CloudflareQuickTunnels.Layout.app.directory
        let file = { (slot: String, part: String) in "\(dir)/\(slot).\(part)" }
        let spare = "00000000000000a1", api = "00000000000000a2"

        guest.sh(CloudflareQuickTunnels.startSlotScript(.init(name: spare, relayPort: 20300, tunnel: nil)))
        let spareTunnel = guest.started(pidfile: file(spare, "tunnel.pid"), log: file(spare, "tunnel.log"),
                                        showing: "trycloudflare")
        pids.append(spareTunnel)
        expect(guest.read(file(spare, "tunnel.log")).contains("args tunnel --no-autoupdate --url http://127.0.0.1:20300")
               && !guest.read(file(spare, "tunnel.log")).contains("--no-tls-verify")
               && guest.read(file(spare, "relay.pid")).isEmpty,
               "quick under sh: the spare is a tunnel to its loopback port, no relay yet")

        guest.sh(CloudflareQuickTunnels.startSlotScript(.init(name: api, relayPort: 20301, tunnel: quickAPI)))
        let apiTunnel = guest.started(pidfile: file(api, "tunnel.pid"), log: file(api, "tunnel.log"), showing: "trycloudflare")
        let apiRelay = guest.started(pidfile: file(api, "relay.pid"), log: file(api, "relay.log"), showing: "args")
        pids += [apiTunnel, apiRelay]
        expect(guest.read(file(api, "tunnel.log")).contains("--url https://127.0.0.1:20301 --no-tls-verify")
               && guest.read(file(api, "relay.log")).contains(
                   "args TCP-LISTEN:20301,bind=127.0.0.1,fork,reuseaddr TCP:172.17.0.3:443")
               && guest.read(file(api, "assigned")) == quickAPI.name,
               "quick under sh: a fresh https slot, assigned, its relay to the container")

        let listed = CloudflareQuickTunnels.parseList(guest.sh(CloudflareQuickTunnels.listScript()))
        expectEqual(listed.slots[spare], .init(alive: true, https: false, relayPort: 20300, assigned: nil,
                                               url: "https://quick-\(spareTunnel ?? 0).trycloudflare.com"),
                    "quick under sh: the spare listed alive, unassigned, with its address")
        expectEqual(listed.slots[api]?.assigned, quickAPI.name, "quick under sh: an assignment read back from the VM")
        expect(listed.slots[api]?.relayAlive == true && listed.slots[api]?.relayTarget == "172.17.0.3:443"
               && listed.orphans.isEmpty, "quick under sh: its relay listed alive with its target, no orphans")

        let relay = CloudflareQuickTunnels.Relay(slot: spare, relayPort: 20300, tunnel: quickWeb)
        guest.sh(CloudflareQuickTunnels.assignScript(relay))
        let firstRelay = guest.started(pidfile: file(spare, "relay.pid"), log: file(spare, "relay.log"), showing: "args")
        pids.append(firstRelay)
        expect(isAlive(firstRelay) && isAlive(spareTunnel) && guest.read(file(spare, "tunnel.pid")).contains("\(spareTunnel ?? 0)")
               && guest.read(file(spare, "relay.log")).contains("TCP:172.17.0.2:80"),
               "quick under sh: a join starts the relay only, the tunnel (and its address) stays")

        let moved = CloudflareQuickTunnels.Tunnel(key: quickWeb.key, port: 80, service: "http://172.17.0.9:80")
        guest.sh(CloudflareQuickTunnels.relayScript(.init(slot: spare, relayPort: 20300, tunnel: moved)))
        let secondRelay = guest.started(pidfile: file(spare, "relay.pid"), log: file(spare, "relay.log"),
                                        showing: "TCP:172.17.0.9:80")
        pids.append(secondRelay)
        expect(ended(firstRelay) && isAlive(secondRelay) && isAlive(spareTunnel)
               && guest.read(file(spare, "relay-target")) == "172.17.0.9:80",
               "quick under sh: a moved container gets a new relay under the same tunnel")

        guest.sh(CloudflareQuickTunnels.stopSlotScript(spare))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: guest.moved(dir))) ?? []
        expect(ended(spareTunnel) && ended(secondRelay) && isAlive(apiTunnel) && !left.contains { $0.hasPrefix(spare) },
               "quick under sh: a leave stops that slot's tunnel and relay and deletes its files, nothing else")

        // An update: the unassigned spare runs the old program, so it goes.
        guest.sh(CloudflareQuickTunnels.startSlotScript(.init(name: spare, relayPort: 20300, tunnel: nil)))
        let oldSpare = guest.started(pidfile: file(spare, "tunnel.pid"), log: file(spare, "tunnel.log"), showing: "trycloudflare")
        pids.append(oldSpare)
        ExtensionStore.stopQuickSpares { guest.sh($0) }
        expect(ended(oldSpare) && isAlive(apiTunnel) && isAlive(apiRelay),
               "quick under sh: an update stops the spare, addresses in use stay up")

        // A process an older DockZ started straight at a container.
        let legacy = "sh -c " + ExtensionGuestScripts.quoted("echo legacy; exec sleep 30")
        guest.sh(ExtensionGuestScripts.startDetached(legacy, pidfile: "\(dir)/1a59e7fbd1e3cc6f.pid",
                                                     log: "\(dir)/1a59e7fbd1e3cc6f.log"))
        let old = guest.started(pidfile: "\(dir)/1a59e7fbd1e3cc6f.pid", log: "\(dir)/1a59e7fbd1e3cc6f.log",
                                showing: "legacy")
        pids.append(old)
        let orphans = CloudflareQuickTunnels.parseList(guest.sh(CloudflareQuickTunnels.listScript())).orphans
        expectEqual(orphans, ["1a59e7fbd1e3cc6f.pid"], "quick under sh: an older DockZ's pidfile listed as an orphan")
        guest.sh(CloudflareQuickTunnels.stopOrphanScript("1a59e7fbd1e3cc6f.pid"))
        expect(ended(old) && isAlive(apiTunnel), "quick under sh: the orphan stops by its pidfile, nothing else")

        guest.sh(CloudflareQuickTunnels.stopAllScript())
        let rest = (try? FileManager.default.contentsOfDirectory(atPath: guest.moved(dir))) ?? []
        expect(ended(apiTunnel) && ended(apiRelay) && rest.isEmpty,
               "quick under sh: stopping all ends tunnels and relays by pidfile and leaves the folder empty")
    }
}
