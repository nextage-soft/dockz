import Foundation

/// `DockzApp cloudflare-quick-live [--socket <path>]`: the Quick slot design
/// against the real VM and trycloudflare.com, no UI. It drives the running
/// app's VM through debug-shell.sock with the same scripts the sync uses,
/// in its own folder and relay ports (`layout`), so the app's sync never
/// sees, reuses or stops what it starts. Steps, each timed:
/// a. a spare slot until its address resolves at trycloudflare's name servers
/// b. two tiny HTTP servers in the VM, then a "join": the spare gets a relay
/// c. from the Mac (its resolver never asked, the IP looked up before the
///    clock starts), time from the join to the first 200 with the server's
///    token. Target: under 2 s.
/// d. the relay moved to the second server: the same address serves its token
/// e. a "leave": tunnel and relay stop, the address stops serving
/// f. everything it started stops by pidfile, on failure and Ctrl-C too
/// Exit: 0 pass, 1 a step failed, 3 steps passed but the join missed 2 s.
enum CloudflareQuickLiveTest {
    static let layout = CloudflareQuickTunnels.Layout(directory: "\(CloudflareExtension.runDirectory)/quick-livetest",
                                                      relayPorts: 20400...20419)
    static let serverPorts = (first: 20420, second: 20421)
    static let joinTarget: TimeInterval = 2
    static let poll: TimeInterval = 0.5

    static func run(arguments: [String]) -> Never {
        let socket = arguments.firstIndex(of: "--socket")
            .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            ?? DebugSocketShellRunner.defaultSocketPath()
        let run = LiveRun(socket: socket)
        // Ctrl-C still cleans the VM up.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            print("\ninterrupted, cleaning up")
            run.cleanup()
            exit(130)
        }
        interrupt.resume()
        print("cloudflare-quick-live: \(socket), folder \(layout.directory), relay ports \(layout.relayPorts)")
        run.steps()
        run.cleanup()
        exit(run.summary())
    }

    final class LiveRun {
        let socket: String
        var results: [Result] = []
        private let lock = NSLock()
        private var cleaned = false

        init(socket: String) { self.socket = socket }

        func shell(_ script: String, timeout: TimeInterval = 30) -> String? {
            DebugSocketShellRunner.run(script, socketPath: socket, timeout: timeout)
        }

        @discardableResult
        func record(_ name: String, _ ok: Bool, _ seconds: TimeInterval? = nil, _ detail: String = "") -> Bool {
            let result = Result(name: name, ok: ok, seconds: seconds, detail: detail)
            results.append(result)
            print(result.line)
            return ok
        }

        /// Polls `body` every `poll` seconds until it returns a value or
        /// `limit` passes.
        func until<T>(_ limit: TimeInterval, every pause: TimeInterval = CloudflareQuickLiveTest.poll,
                      _ body: () -> T?) -> T? {
            let end = Date().addingTimeInterval(limit)
            while Date() < end {
                if let value = body() { return value }
                Thread.sleep(forTimeInterval: pause)
            }
            return nil
        }

        func steps() {
            guard preflight(), let (slot, url) = spare() else { return }
            let host = String(url.dropFirst("https://".count))
            let tokens = (first: CloudflareQuickTunnels.newSlotName(), second: CloudflareQuickTunnels.newSlotName())
            guard servers(tokens) else { return }
            let first = CloudflareQuickTunnels.Tunnel(key: "livetest:web", port: 80,
                                                      service: "http://127.0.0.1:\(serverPorts.first)")
            let relay = CloudflareQuickTunnels.Relay(slot: slot, relayPort: layout.relayPorts.lowerBound, tunnel: first)
            // The address resolved in step a, as the app knows before a join
            // takes the spare: its IP is looked up before the clock starts.
            guard let address = resolve(host) else {
                record("Mac: resolve at \(CloudflareQuickTunnels.resolvers.joined(separator: ", "))", false)
                return
            }
            // c. join and first answer from the Mac.
            let joined = Date()
            guard record("join: relay started", shell(CloudflareQuickTunnels.assignScript(relay, layout: layout)) != nil,
                         seconds(since: joined)) else { return }
            var last = Fetch(status: nil, body: "", error: nil)
            let served = until(30, every: 0.25) { () -> Bool? in
                last = fetch(host, at: address)
                return last.serves(tokens.first) ? true : nil
            } != nil
            let joinTime = seconds(since: joined)
            guard record("join → first 200 with the token, from the Mac", served, joinTime,
                         served ? "target < \(Int(joinTarget)) s: \(joinTime < joinTarget ? "met" : "MISSED")"
                             : "last: \(last.summary)") else { return }
            // d. the container "moved": relay only, same tunnel.
            let moved = CloudflareQuickTunnels.Relay(slot: slot, relayPort: relay.relayPort, tunnel: .init(
                key: "livetest:web", port: 80, service: "http://127.0.0.1:\(serverPorts.second)"))
            let movedAt = Date()
            _ = shell(CloudflareQuickTunnels.relayScript(moved, layout: layout))
            let second = until(30, every: 0.25) { () -> Bool? in
                last = fetch(host, at: address)
                return last.serves(tokens.second) ? true : nil
            } != nil
            let sameURL = CloudflareQuickTunnels.parseList(shell(CloudflareQuickTunnels.listScript(layout)) ?? "")
                .slots[slot]?.url == url
            record("relay moved → same address serves the second server", second && sameURL, seconds(since: movedAt),
                   second ? (sameURL ? "address unchanged" : "address CHANGED") : "last: \(last.summary)")
            // e. leave.
            let leftAt = Date()
            _ = shell(CloudflareQuickTunnels.stopSlotScript(slot, layout: layout))
            let gone = until(30, every: 0.25) { () -> Bool? in
                last = fetch(host, at: address)
                return last.serves(tokens.second) || last.serves(tokens.first) ? nil : true
            } != nil
            record("leave → address no longer serves the token", gone, seconds(since: leftAt), "last: \(last.summary)")
        }

        /// The VM answers, and has cloudflared, socat, nslookup and wget.
        /// Leftovers of an earlier run that was killed go first.
        private func preflight() -> Bool {
            let program = ExtensionGuestScripts.quoted(CloudflareExtension.program)
            let started = Date()
            let output = shell("""
            \(CloudflareQuickTunnels.stopAllScript(layout))
            [ -x \(program) ] && echo LIVE-HAS-cloudflared
            for c in socat nslookup wget; do command -v $c >/dev/null 2>&1 && echo LIVE-HAS-$c; done
            \(program) tunnel --help 2>&1 | grep -q -- --no-tls-verify && echo LIVE-HAS-no-tls-verify
            """)
            guard let output else {
                return record("VM answers on \(socket)", false, nil, "is DockZ running with its VM up?")
            }
            var ok = record("VM answers", true, seconds(since: started))
            for tool in ["cloudflared", "socat", "nslookup", "wget", "no-tls-verify"] {
                let found = output.contains("LIVE-HAS-\(tool)")
                if !found { ok = record("VM has \(tool)", false) && ok }
            }
            if ok { record("VM has cloudflared, socat, nslookup, wget, and --no-tls-verify", true) }
            return ok
        }

        /// a. A spare slot, until its address is out and resolves.
        private func spare() -> (slot: String, url: String)? {
            let slot = CloudflareQuickTunnels.newSlotName()
            let started = Date()
            let script = CloudflareQuickTunnels.startSlotScript(
                .init(name: slot, relayPort: layout.relayPorts.lowerBound, tunnel: nil), layout: layout)
            guard shell(script) != nil else {
                record("spare: started", false)
                return nil
            }
            let url: String? = until(60) {
                CloudflareQuickTunnels.parseList(shell(CloudflareQuickTunnels.listScript(layout)) ?? "").slots[slot]?.url
            }
            guard let url, record("spare: address handed out (\(url))", true, seconds(since: started)) else {
                let log = shell("tail -n 15 \(ExtensionGuestScripts.quoted("\(layout.directory)/\(slot).tunnel.log"))")
                record("spare: address handed out", false, seconds(since: started), "log: \(log ?? "-")")
                return nil
            }
            let resolved = until(60) {
                shell(CloudflareQuickTunnels.checkScript([url])).map(CloudflareQuickTunnels.parseCheck)?
                    .contains(url) == true ? true : nil
            } != nil
            guard record("spare: address resolves at trycloudflare's name servers", resolved, seconds(since: started))
            else { return nil }
            return (slot, url)
        }

        /// b. The two servers the join and the move point at.
        private func servers(_ tokens: (first: String, second: String)) -> Bool {
            let started = Date()
            let output = shell(startServerScript(index: 1, port: serverPorts.first, token: tokens.first) + "\n"
                + startServerScript(index: 2, port: serverPorts.second, token: tokens.second)) ?? ""
            let ok = output.contains("LIVE-SERVER \(tokens.first)") && output.contains("LIVE-SERVER \(tokens.second)")
            return record("two HTTP servers in the VM answer their tokens", ok, seconds(since: started),
                          ok ? "" : output.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        /// f. Everything in the live test's folder, by pidfile, then the
        /// folder. Once, whichever way the run ends.
        func cleanup() {
            lock.lock()
            defer { lock.unlock() }
            guard !cleaned else { return }
            cleaned = true
            let started = Date()
            let folder = ExtensionGuestScripts.quoted(layout.directory)
            let output = shell("\(CloudflareQuickTunnels.stopAllScript(layout))\nrmdir \(folder) 2>/dev/null\n"
                + "[ -e \(folder) ] && echo LIVE-LEFT || echo LIVE-CLEAN")
            record("cleanup: every process stopped by pidfile, folder gone", output?.contains("LIVE-CLEAN") == true,
                   seconds(since: started), output == nil ? "no answer from the VM" : "")
        }

        /// Prints the summary and gives the exit code.
        func summary() -> Int32 {
            let failed = results.filter { !$0.ok }
            let missed = results.contains { $0.detail.contains("MISSED") }
            print("")
            results.forEach { print($0.line) }
            let verdict = !failed.isEmpty ? "FAIL" : missed ? "PASS, but the join missed the 2 s target" : "PASS"
            print("\ncloudflare-quick-live: \(verdict)")
            return !failed.isEmpty ? 1 : missed ? 3 : 0
        }
    }
}
