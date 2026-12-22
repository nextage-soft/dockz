import Foundation

/// The guest shell runner must finish when the script does, whatever the
/// script leaves running, and machine ssh must not need the global VM route.
extension TestRunner {
    static func guestShell() {
        runnerStopsAtEndMarker()
        runnerSurvivesScriptExit()
        runnerHonoursDeadline()
        runnerWriteHonoursDeadline()
        syncRestartReleasesSession()
        machineSSHPinned()
    }

    private static func socketPair() -> (Int32, Int32)? {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return nil }
        return (fds[0], fds[1])
    }

    /// The peer keeps its end open (as a background job holding the session
    /// does): the output must come back at the end marker, not at EOF.
    private static func runnerStopsAtEndMarker() {
        guard let (ours, peer) = socketPair() else { return expect(false, "guest shell: socketpair") }
        defer { close(ours); close(peer) }
        let text = "prompt# \(GuestShellRunner.beginMarker)\nhello\n\(GuestShellRunner.endMarker)\n"
        _ = text.withCString { write(peer, $0, strlen($0)) }
        let started = Date()
        let output = GuestShellRunner.collectOutput(fd: ours, deadline: Date().addingTimeInterval(5))
        expectEqual(output, "hello", "guest shell: payload between the markers")
        expect(Date().timeIntervalSince(started) < 1, "guest shell: returns at the end marker, not at EOF")
    }

    /// A script that exits early (success paths do) still yields its output:
    /// the fenced form runs in a real shell and the payload comes back.
    private static func runnerSurvivesScriptExit() {
        func payload(of script: String) -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", GuestShellRunner.fenced(script)]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            process.waitUntilExit()
            return GuestShellRunner.payload(in: pipe.fileHandleForReading.readDataToEndOfFile())
        }
        expectEqual(payload(of: "echo done; exit 0"), "done", "guest shell: exit in the script keeps the end marker")
        expectEqual(payload(of: "echo before; exec true"), "before", "guest shell: exec in the script keeps the end marker")
        expectEqual(payload(of: "x=1\necho $x"), "1", "guest shell: plain multi-line script unchanged")
    }

    private static func runnerHonoursDeadline() {
        guard let (ours, peer) = socketPair() else { return expect(false, "guest shell: socketpair") }
        defer { close(ours); close(peer) }
        let started = Date()
        let output = GuestShellRunner.collectOutput(fd: ours, deadline: Date().addingTimeInterval(0.3))
        expect(output == nil && Date().timeIntervalSince(started) < 2,
               "guest shell: silent session gives up at the deadline")
    }

    /// A guest that stops reading fills the socket buffer: the write must
    /// give up at the deadline, not spin on EAGAIN forever.
    private static func runnerWriteHonoursDeadline() {
        guard let (ours, peer) = socketPair() else { return expect(false, "guest shell: socketpair") }
        defer { close(ours); close(peer) }
        _ = fcntl(ours, F_SETFL, fcntl(ours, F_GETFL) | O_NONBLOCK)
        let started = Date()
        let written = GuestShellRunner.writeAll(ours, [UInt8](repeating: 65, count: 8 * 1024 * 1024),
                                                deadline: Date().addingTimeInterval(0.3))
        expect(!written && Date().timeIntervalSince(started) < 2,
               "guest shell: a write the guest never reads gives up at the deadline")
    }

    /// Runs the sync script's service-restart loop with stand-in rc-service
    /// and setsid (the restart sleeps 3 s). Its stdout must reach EOF at once:
    /// a background job holding it kept the 2378 session open in the guest.
    private static func syncRestartReleasesSession() {
        let script = GuestRootfsSync.script(for: [])
        guard let loopStart = script.range(of: "for svc in"),
              let loopEnd = script.range(of: "done", range: loopStart.upperBound..<script.endIndex) else {
            return expect(false, "guest sync: restart loop found")
        }
        let loop = String(script[loopStart.lowerBound..<loopEnd.upperBound])
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bin) }
        let stubs = [
            "rc-service": "#!/bin/sh\n[ \"$2\" = status ] && exit 0\nsleep 3\n",
            "setsid": "#!/bin/sh\nexec \"$@\"\n",
        ]
        do {
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            for (name, body) in stubs {
                let url = bin.appendingPathComponent(name)
                try body.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        } catch {
            return expect(false, "guest sync: stubs written (\(error))")
        }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "changed_services=dockz-agent\n\(loop)\necho finished"]
        shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
        let output = Pipe()
        shell.standardOutput = output
        shell.standardInput = FileHandle.nullDevice
        let started = Date()
        do { try shell.run() } catch { return expect(false, "guest sync: loop runs (\(error))") }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()
        expect(text.contains("finished") && Date().timeIntervalSince(started) < 2,
               "guest sync: delayed service restart does not hold the shell session")
    }

    private static func machineSSHPinned() {
        let pinned = MachineSSHKey.sshArguments(ip: "192.168.64.7", remoteCommand: ["cat", "/x"],
                                                connectTimeout: 4, interface: "bridge100")
        expect(pinned.contains("ProxyCommand=/usr/bin/nc -b bridge100 -G 4 %h %p"),
               "machine ssh: connects through nc pinned to the VM interface, with its connect timeout")
        expectEqual(Array(pinned.suffix(3)), ["root@192.168.64.7", "cat", "/x"],
                    "machine ssh: options first, then destination and remote command")
        // An IP on no local subnet: no interface, so no ProxyCommand.
        let plain = MachineSSHKey.sshArguments(ip: "203.0.113.9")
        expect(!plain.contains { $0.hasPrefix("ProxyCommand") }, "machine ssh: no proxy without a VM interface")
        // Without the proxy only ssh's own timeout bounds the connect.
        expect(plain.contains("ConnectTimeout=\(MachineSSHKey.defaultConnectTimeout)")
               && pinned.contains("ConnectTimeout=4"), "machine ssh: connect always bounded")
    }
}
