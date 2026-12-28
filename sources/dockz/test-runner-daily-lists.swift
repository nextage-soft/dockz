import Foundation

/// Ticked rows, containers that stay down after a restart, and ports that do
/// not lead to their container.
extension TestRunner {
    static func listSelection() {
        var selection = ListSelection()
        selection.toggle(["a"])
        expect(selection.mark(of: ["a", "b"]) == .some && selection.mark(of: ["a"]) == .all && selection.mark(of: []) == .none,
               "list selection: none, some, all")
        selection.toggle(["a", "b"])
        expect(selection.mark(of: ["a", "b"]) == .all, "list selection: a half ticked group becomes ticked")
        selection.keep(only: ["b", "c"])
        expect(selection.ids == ["b"], "list selection: a row no longer shown is not selected")
        selection.toggle(["b"])
        expect(selection.ids.isEmpty, "list selection: ticking again clears")
    }

    static func restartReminder() { MainActor.assumeIsolated { remindsAfterRestart() } }

    @MainActor private static func remindsAfterRestart() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-running-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        func list(_ states: [String: Bool]) -> [ContainerSummary] {
            states.map { joinedContainer($0.key, ip: nil, ports: [], running: $0.value) }
        }
        let start = Date(), later = start.addingTimeInterval(RestartReminder.settle + 1)
        func boot(_ states: [String: Bool]) -> RestartReminder {
            let reminder = RestartReminder(file: { file })
            reminder.engineUp(now: start)
            reminder.observe(list(states.mapValues { _ in false }), now: start)
            expect(reminder.missing.isEmpty, "restart reminder: waits for Docker to start its own")
            reminder.observe(list(states), now: later)
            return reminder
        }
        let first = boot(["web": true, "db": true, "job": true, "old": false])
        expect(first.missing.isEmpty, "restart reminder: nothing to say the first time")
        first.observe(list(["web": true, "db": true, "job": true, "old": false, "stopped-by-user": true]), now: later)
        first.observe(list(["web": true, "db": true, "job": true, "old": false, "stopped-by-user": false]), now: later)
        first.engineLeaving()
        first.observe(list(["web": false, "db": false, "job": false]), now: later)

        // db has a restart policy, job was run with --rm.
        let second = boot(["web": false, "db": true, "old": false, "stopped-by-user": false])
        expectEqual(second.missing.map(\.name), ["web"], "restart reminder: names what ran and was not started again")
        second.engineLeaving()
        expect(second.missing.isEmpty, "restart reminder: nothing shown while the engine is away")

        let third = boot(["web": false, "db": true])
        expectEqual(third.missing.map(\.name), ["web"], "restart reminder: still remembered when not answered yet")
        third.observe(list(["web": true, "db": true]), now: later)
        expect(third.missing.isEmpty, "restart reminder: goes when it runs")

        let fourth = boot(["web": false, "db": false])
        expectEqual(Set(fourth.missing.map(\.name)), ["web", "db"], "restart reminder: several")
        fourth.dismiss()
        expect(boot(["web": false, "db": false]).missing.isEmpty, "restart reminder: dismissed is not asked again")
    }

    static func portProblems() {
        let parsed = PortListener.parse("p10\ncpostgres\nf7\nPTCP\nn127.0.0.1:5432\nf8\nPTCP\nn[::1]:5432\np20\ncDockZ\nf3\nPUDP\nn*:53\nnjunk\n")
        expectEqual(parsed, [.init(pid: 10, name: "postgres", isUDP: false, address: "127.0.0.1", port: 5432),
                             .init(pid: 10, name: "postgres", isUDP: false, address: "[::1]", port: 5432),
                             .init(pid: 20, name: "DockZ", isUDP: true, address: "*", port: 53)], "port owners: lsof fields")
        let lan = PortListener(pid: 30, name: "vpn", isUDP: false, address: "10.0.0.2", port: 8080)
        expectEqual(PortProblem.find(tcp: [5432, 8080, 9000], failed: ["tcp/9000", "udp/53"], listeners: parsed + [lan], ownPID: 20),
                    [.init(port: 53, isUDP: true, owner: "DockZ", blocked: true),
                     .init(port: 5432, isUDP: false, owner: "postgres", blocked: false),
                     .init(port: 9000, isUDP: false, owner: nil, blocked: true)],
                    "port problems: taken, shadowed on localhost, and an app on another address is none")

        // For real: another process holds the port, then lets go.
        let holder = Process(), out = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        guard case .success(let fd) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_STREAM)
        else { return expect(false, "port problems: a free port") }
        let port = boundPort(fd)
        close(fd)
        holder.arguments = ["-l", "127.0.0.1", String(port)]
        holder.standardOutput = out
        holder.standardInput = Pipe()
        guard (try? holder.run()) != nil else { return expect(false, "port problems: nc runs") }
        defer { if holder.isRunning { holder.terminate() } }
        var seen: [PortListener] = []
        expect(spin { seen = PortListener.lookUp(tcp: [port], udp: []); return !seen.isEmpty }, "port problems: lsof finds the owner")
        expectEqual(seen.map(\.name), ["nc"], "port problems: names it")

        let forwarder = PortForwarder { _, completion in completion(.failure(POSIXError(.ECONNREFUSED))) }
        let lock = NSLock()
        var told: [Set<String>] = []
        forwarder.onFailuresChanged = { failed in lock.lock(); told.append(failed); lock.unlock() }
        func last(_ expected: Set<String>) -> Bool { lock.lock(); defer { lock.unlock() }; return told.last == expected }
        let wanted: DockerAPIClient.PortBindings = [port: .init(listenAddress: "127.0.0.1", guestAddress: "127.0.0.1")]
        forwarder.sync(tcp: wanted, udp: [:])
        expect(spin { last(["tcp/\(port)"]) }, "port problems: a port that cannot be bound is reported")
        holder.terminate()
        holder.waitUntilExit()
        expect(spin { forwarder.sync(tcp: wanted, udp: [:]); return last([]) }, "port problems: bound by itself once it is free")
        forwarder.stopAll()
    }

    static func localPortProbe() {
        func read(_ text: String) -> LocalPortProbe.Answer { LocalPortProbe.read(Data(text.utf8)) }
        expectEqual(read("HTTP/1.1 404 Not Found\r\n"), .web(scheme: "http"), "port click: any HTTP answer is a web page")
        expectEqual(read("HTTP/1.1 400 Bad Request\r\n\r\nThe plain HTTP request was sent to HTTPS port"), .web(scheme: "https"),
                    "port click: a server that wants HTTPS")
        expectEqual(LocalPortProbe.read(Data([0x15, 0x03, 0x01, 0, 2])), .web(scheme: "https"), "port click: TLS alert")
        expectEqual(read("-ERR wrong number of arguments\r\n"), .other, "port click: redis is copied")
        expectEqual(LocalPortProbe.read(Data()), .other, "port click: closed without a word is copied (postgres)")
        expectEqual(LocalPortProbe.read(nil), .web(scheme: "http"), "port click: a slow server still opens")
        var answer: LocalPortProbe.Answer?
        guard case .success(let fd) = PortForwardListenSocket.open(address: "127.0.0.1", port: 0, type: SOCK_STREAM)
        else { return expect(false, "port click: listens") }
        let server = ListeningSocketSource(fd: fd, queue: DispatchQueue(label: "test.probe")) {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = "HTTP/1.0 200 OK\r\n\r\nhi".withCString { write(client, $0, strlen($0)) }
            close(client)
        }
        LocalPortProbe.ask(port: boundPort(fd)) { answer = $0 }
        expect(spin { answer != nil } && answer == .web(scheme: "http"), "port click: asks a real port")
        server.stop()
    }
}
