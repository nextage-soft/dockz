import Foundation

/// Containers lost the internet after the Mac switched networks while the
/// Mac itself was online (2026-12-17), until the VM restarted. These check
/// the pieces that decide a VM's NAT is broken and limit how often it is
/// re-attached (vm-network-egress-check.swift).
extension TestRunner {
    static func networkRepair() {
        // The guest script in a real shell, with `nc` faked: it succeeds only
        // for the IPs listed in $UP.
        func run(up: [String]) -> String {
            let fakeNC = #"nc() { for ip in $UP; do [ "$ip" = "$3" ] && return 0; done; return 1; }"#
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Through the runner's fencing, as in the guest: a success that
            // ends the script early must still reach the caller.
            process.arguments = ["-c", GuestShellRunner.fenced(fakeNC + "\n" + VMNetworkEgressCheck.script)]
            process.environment = ["UP": up.joined(separator: " ")]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            process.waitUntilExit()
            return GuestShellRunner.payload(in: pipe.fileHandleForReading.readDataToEndOfFile()) ?? ""
        }
        let first = VMNetworkEgressCheck.destinations[0].ip, second = VMNetworkEgressCheck.destinations[1].ip
        expectEqual(VMNetworkEgressCheck.parse(run(up: [first, second])), true, "egress: first destination answers")
        expectEqual(VMNetworkEgressCheck.parse(run(up: [second])), true, "egress: one blocked destination is not an outage")
        expectEqual(VMNetworkEgressCheck.parse(run(up: [])), false, "egress: no destination answers")
        expect(!run(up: [first]).contains(VMNetworkEgressCheck.failMarker), "egress: stops at the first success")
        expect(VMNetworkEgressCheck.script.contains("-w \(VMNetworkEgressCheck.timeoutSeconds)"),
               "egress: every try is time-bounded")

        expectEqual(VMNetworkEgressCheck.parse("noise\r\nDOCKZ-EGRESS-FAIL\n"), false, "egress: marker among output")
        expect(VMNetworkEgressCheck.parse("") == nil, "egress: no output is no verdict")
        expect(VMNetworkEgressCheck.parse("DOCKZ-EGRESS-OKAY") == nil, "egress: marker must match whole word")

        // Only "guest cannot, Mac can" is a broken NAT.
        expectEqual(VMNetworkEgressCheck.verdict(guestReachesOutside: true, macReachesOutside: false), .healthy,
                    "verdict: guest online")
        expectEqual(VMNetworkEgressCheck.verdict(guestReachesOutside: false, macReachesOutside: true), .natBroken,
                    "verdict: guest offline, Mac online")
        expectEqual(VMNetworkEgressCheck.verdict(guestReachesOutside: false, macReachesOutside: false), .macOffline,
                    "verdict: Mac offline is not repaired")
        expectEqual(VMNetworkEgressCheck.verdict(guestReachesOutside: nil, macReachesOutside: true), .unknown,
                    "verdict: unreachable guest shell")

        // Re-attach limits: interval, futile repairs, reset on network change.
        var policy = VMNetworkRepairPolicy()
        expect(policy.allowsRepair(at: 1000), "repair: first repair allowed")
        policy.recordRepair(at: 1000)
        expect(!policy.allowsRepair(at: 1000 + policy.minimumInterval - 1), "repair: not again within the interval")
        expect(policy.allowsRepair(at: 1000 + policy.minimumInterval), "repair: allowed after the interval")
        for round in 1...policy.maxFutileRepairs {
            policy.recordRepair(at: 1000 + Double(round) * 100)
            policy.recordOutcome(recovered: false)
        }
        expect(!policy.allowsRepair(at: 10_000), "repair: stops after repeated futile repairs")
        policy.networkChanged()
        expect(policy.allowsRepair(at: 10_000), "repair: a Mac network change allows it again")
        policy.recordOutcome(recovered: false)
        policy.recordOutcome(recovered: true)
        expectEqual(policy.futileRepairs, 0, "repair: a successful repair clears the count")

        // The switch defaults on, also for configs written before it existed.
        let old = try? JSONDecoder().decode(DockzSettings.self, from: Data(#"{"cpuCount":2}"#.utf8))
        expectEqual(old?.autoRepairNetwork, true, "settings: auto-repair on for an older config")
        let off = try? JSONDecoder().decode(DockzSettings.self, from: Data(#"{"autoRepairNetwork":false}"#.utf8))
        expectEqual(off?.autoRepairNetwork, false, "settings: auto-repair off is kept")

        // The Mac-side check connects through normal routing (no interface pin).
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        let fd = bound ? PinnedTCPConnect.connect(ip: "127.0.0.1", port: port, interfaceIndex: nil, timeout: 2) : nil
        expect(fd != nil, "egress: unpinned connect reaches a listener")
        if let fd { close(fd) }
        close(listener)
    }
}
