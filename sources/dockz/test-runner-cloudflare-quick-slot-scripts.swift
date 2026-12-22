import Foundation

/// Quick slots: reading the VM's list, and the checks and order of the
/// shell lines (folder, relay range, quoting, assignment before relay).
extension TestRunner {
    static func cloudflareQuickListParsing() {
        let output = """
        DOCKZ-CF-QUICK-SLOT 00000000000000a1 1 http://127.0.0.1:20300 - 0 -
        DOCKZ-CF-QUICK-URL 00000000000000a1 https://api.trycloudflare.com
        DOCKZ-CF-QUICK-URL 00000000000000a1 \(spareURL)
        DOCKZ-CF-QUICK-SLOT 00000000000000a2 1 https://127.0.0.1:20301 \(quickAPI.name) 1 172.17.0.3:443
        DOCKZ-CF-QUICK-SLOT 00000000000000a3 0 http://127.0.0.1:20302 \(quickWeb.name) 0 172.17.0.2:80
        DOCKZ-CF-QUICK-SLOT ../x 1 http://127.0.0.1:20303 - 0 -
        DOCKZ-CF-QUICK-SLOT 00000000000000a4 1 http://10.0.0.1:20304 - 0 -
        DOCKZ-CF-QUICK-SLOT 00000000000000a5 1 http://127.0.0.1:20305 web;reboot 0 -
        DOCKZ-CF-QUICK-SLOT 00000000000000a6 1 http://127.0.0.1:20306 - 1 1.2.3.4:80;reboot
        DOCKZ-CF-QUICK-ORPHAN 1a59e7fbd1e3cc6f.pid
        DOCKZ-CF-QUICK-ORPHAN ../../etc/x.pid
        DOCKZ-CF-QUICK-NOSOCAT
        DOCKZ-CF-QUICK-LISTEN 20301
        """
        let listing = CloudflareQuickTunnels.parseList(output)
        expectEqual(listing.slots, [
            "00000000000000a1": .init(alive: true, https: false, relayPort: 20300, assigned: nil, url: spareURL),
            "00000000000000a2": .init(alive: true, https: true, relayPort: 20301, assigned: quickAPI.name,
                                      relayAlive: true, relayTarget: "172.17.0.3:443"),
            "00000000000000a3": .init(alive: false, https: false, relayPort: 20302, assigned: quickWeb.name,
                                      relayAlive: false, relayTarget: "172.17.0.2:80"),
        ], "quick list: slots with assignment, relay and address read, odd lines dropped")
        expect(listing.orphans == ["1a59e7fbd1e3cc6f.pid"] && listing.socatMissing && listing.listening == [20301],
               "quick list: orphans (plain names only), socat missing, ports in use")
        expect(CloudflareQuickTunnels.parseList("").isEmpty && !listing.isEmpty,
               "quick list: empty means nothing for Account mode to stop")
    }

    static func cloudflareQuickScriptChecks() {
        let app = CloudflareQuickTunnels.Layout.app
        let list = CloudflareQuickTunnels.listScript()
        expect(list.contains("d='/run/dockz-ext/cloudflared/quick'") && list.contains("-ge 20300")
               && list.contains("-le 20399") && list.contains("command -v socat"),
               "quick scripts: the app's folder and relay range by default")
        let live = CloudflareQuickTunnels.Layout(directory: "/run/dockz-ext/cloudflared/quick-livetest",
                                                 relayPorts: 20400...20419)
        let relay = CloudflareQuickTunnels.Relay(slot: "00000000000000a1", relayPort: 20400, tunnel: quickWeb)
        let liveScripts = [CloudflareQuickTunnels.listScript(live), CloudflareQuickTunnels.stopAllScript(live),
                           CloudflareQuickTunnels.assignScript(relay, layout: live),
                           CloudflareQuickTunnels.stopSlotScript("00000000000000a1", layout: live)]
        expect(liveScripts.allSatisfy { $0.contains("quick-livetest") && !$0.contains("cloudflared/quick'") },
               "quick scripts: another folder stays in that folder")
        expect(!CloudflareQuickTunnels.Layout(directory: "/run/x y", relayPorts: 20400...20401).isSafe
               && !CloudflareQuickTunnels.Layout(directory: "/run/../etc", relayPorts: 20400...20401).isSafe
               && !CloudflareQuickTunnels.Layout(directory: "/run/x", relayPorts: 80...81).isSafe
               && CloudflareQuickTunnels.stopAllScript(.init(directory: "run", relayPorts: 20400...20401)).isEmpty,
               "quick scripts: a folder or range that is not plain gives no lines")

        let spare = CloudflareQuickTunnels.startSlotScript(.init(name: "00000000000000a1", relayPort: 20300, tunnel: nil))
        // The command sits quoted inside startDetached's quoted sh -c line.
        expect(spare.contains("tunnel --no-autoupdate --url '\\''http://127.0.0.1:20300'\\''") && !spare.contains("socat")
               && !spare.contains("--no-tls-verify") && !spare.contains(".assigned"),
               "quick scripts: a spare is a tunnel to its loopback port, no relay, no assignment")
        let https = CloudflareQuickTunnels.startSlotScript(.init(name: "00000000000000a2", relayPort: 20301,
                                                                 tunnel: quickAPI))
        expect(https.contains("--url '\\''https://127.0.0.1:20301'\\'' --no-tls-verify")
               && https.contains("socat '\\''TCP-LISTEN:20301,bind=127.0.0.1,fork,reuseaddr'\\'' '\\''TCP:172.17.0.3:443'\\''"),
               "quick scripts: https goes through the relay as TLS, its certificate not checked")
        let appRelay = CloudflareQuickTunnels.Relay(slot: "00000000000000a1", relayPort: 20300, tunnel: quickWeb)
        expect(CloudflareQuickTunnels.assignScript(relay).isEmpty, "quick scripts: a relay port outside the range gives no line")
        let assign = CloudflareQuickTunnels.assignScript(appRelay)
        if let written = assign.range(of: ".assigned'"), let started = assign.range(of: "setsid") {
            expect(written.lowerBound < started.lowerBound, "quick scripts: assigned before the relay starts")
        } else {
            expect(false, "quick scripts: assigning writes .assigned and starts the relay")
        }
        expect(assign.contains("bind=127.0.0.1") && assign.contains("kill -TERM -\"$p\"") && assign.contains("kill -0"),
               "quick scripts: the relay listens on loopback only, the old one and its children go first")
        expect(CloudflareQuickTunnels.startSlotScript(.init(name: "../x", relayPort: 20300, tunnel: nil)).isEmpty
               && CloudflareQuickTunnels.relayScript(.init(slot: "00000000000000a1", relayPort: 80, tunnel: quickWeb)).isEmpty
               && CloudflareQuickTunnels.relayScript(.init(slot: "00000000000000a1", relayPort: 20300, tunnel:
                    .init(key: "k", port: 1, service: "http://1.2.3.4:80;reboot"))).isEmpty
               && CloudflareQuickTunnels.stopSlotScript("a b").isEmpty
               && CloudflareQuickTunnels.stopOrphanScript("../x.pid").isEmpty,
               "quick scripts: a name, port or target that is not plain gives no line")
        let stopAll = CloudflareQuickTunnels.stopAllScript()
        expect(stopAll.contains("kill -TERM -\"$p\"") && stopAll.contains("rm -f '\(app.directory)'/*"),
               "quick scripts: stopping all kills every pidfile's group, then deletes every file")
        let plan = CloudflareQuickTunnels.Plan(stop: ["00000000000000a9"], relays: [appRelay],
                                               start: [.init(name: "00000000000000a1", relayPort: 20300, tunnel: nil)])
        let applied = CloudflareQuickTunnels.applyScript(plan)
        if let stop = applied.range(of: "00000000000000a9.tunnel.pid"), let start = applied.range(of: "tunnel --no-autoupdate") {
            expect(stop.lowerBound < start.lowerBound, "quick scripts: stops run before starts")
        } else {
            expect(false, "quick scripts: a plan's stops and starts all reach the script")
        }
    }
}
