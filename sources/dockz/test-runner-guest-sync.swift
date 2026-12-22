import Foundation

/// Guest files baked into disk.img must not stay broken after the app fixes
/// them, and no vsock relay may cut a stream short after a half-close.
extension TestRunner {
    static func guestSync() {
        guard let guest = ImageBuilderCLI.locateGuestDirectory() else {
            expect(false, "guest sync: guest/ directory found")
            return
        }
        let rootfs = guest.appendingPathComponent("rootfs", isDirectory: true)

        // Every stream relay keeps the other direction open after a
        // half-close (socat's default -t 0.5 dropped late `docker run` output).
        // The request/response listeners (debug shell, extension install) must
        // not: the host closes them after the answer, and a long half-close held
        // the session open for as long as anything a script left running kept
        // its socket.
        let requestResponsePorts: Set<String> = ["\(GuestShellRunner.shellVsockPort)",
                                                 "\(ExtensionGuestTransfer.vsockPort)"]
        if let agent = try? String(contentsOf: rootfs.appendingPathComponent("etc/init.d/dockz-agent"), encoding: .utf8) {
            let lines = agent.split(separator: "\n").map(String.init)
            let starts = lines.indices.filter { lines[$0].contains("start-stop-daemon --start") }
            expect(starts.count >= 6, "socat relays: found in dockz-agent")
            for start in starts {
                // One service: its start-stop-daemon line through the listen address.
                let block = lines[start..<min(start + 4, lines.count)].joined(separator: " ")
                let port = block.components(separatedBy: "VSOCK-LISTEN:").last?.prefix(4) ?? "?"
                let isRequestResponse = requestResponsePorts.contains(String(port))
                expect(block.contains("$RELAY_OPTS") != isRequestResponse,
                       isRequestResponse ? "socat relays: request/response \(port) keeps socat's default half-close"
                                         : "socat relays: \(port) keeps the other direction open")
            }
            expect(agent.contains("RELAY_OPTS=\"-t "), "socat relays: timeout defined")
        } else {
            expect(false, "socat relays: dockz-agent readable")
        }

        // Which bundled files are synced live: services yes, boot path no.
        let files = GuestRootfsSync.bundledFiles(rootfs: rootfs)
        let paths = files.map(\.path)
        expect(paths.contains("etc/init.d/dockz-agent"), "guest sync: agent init script synced")
        expect(paths.contains("usr/local/bin/dockz-print-ip"), "guest sync: helper scripts synced")
        expect(!paths.contains { $0.hasPrefix("boot/") || $0 == "etc/fstab" || $0.hasPrefix("etc/network/") },
               "guest sync: boot-path files left alone")
        // Placeholders filled in at image build (e.g. @SHARE_PATH@ in fstab)
        // would be written raw by a live sync.
        for file in files where String(decoding: file.contents, as: UTF8.self)
            .range(of: "@[A-Z_]+@", options: .regularExpression) != nil {
            expect(false, "guest sync: \(file.path) has a build-time placeholder")
        }
        expect(files.first { $0.path == "etc/init.d/dockz-agent" }?.executable == true,
               "guest sync: init script stays executable")

        // The script replaces only changed files and restarts only services.
        let script = GuestRootfsSync.script(for: [
            .init(path: "etc/init.d/demo", contents: Data("a".utf8), executable: true),
            .init(path: "usr/local/bin/tool", contents: Data("b".utf8), executable: false),
        ])
        expect(script.contains("cmp -s '/etc/init.d/demo.dockz-sync' '/etc/init.d/demo'"), "guest sync: compares before replacing")
        expect(script.contains("changed_services=\"$changed_services demo\""), "guest sync: changed service restarts")
        expect(!script.contains("changed_services=\"$changed_services tool\""), "guest sync: plain files restart nothing")
        expect(script.contains("chmod 644 '/usr/local/bin/tool.dockz-sync'"), "guest sync: keeps file modes")

        guestSyncRestartsInstances()

        expectEqual(GuestRootfsSync.changedPaths(fromOutput: "x\nDOCKZ-SYNC-CHANGED:etc/init.d/dockz-agent\r\nDOCKZ-SYNC-DONE\n"),
                    ["etc/init.d/dockz-agent"], "guest sync: changed paths read back")
        expectEqual(GuestRootfsSync.changedPaths(fromOutput: "DOCKZ-SYNC-DONE"), [], "guest sync: nothing changed")
        expect(GuestRootfsSync.changedPaths(fromOutput: "DOCKZ-SYNC-CHANGED:a") == nil, "guest sync: incomplete run noticed")
    }

    /// Runs the restart part of the sync script under /bin/sh with stub
    /// rc-service and setsid: a changed multiplexed script restarts its
    /// running instances, never a stopped one or another script's.
    private static func guestSyncRestartsInstances() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-sync-restart-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        let initDirectory = root.appendingPathComponent("init.d"), bin = root.appendingPathComponent("bin")
        let log = root.appendingPathComponent("restarted")
        try? FileManager.default.createDirectory(at: initDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["dockz-ext", "dockz-ext.tailscale", "dockz-ext.stopped", "dockz-extra", "other.one"] {
            FileManager.default.createFile(atPath: initDirectory.appendingPathComponent(name).path, contents: Data())
        }
        let stubs = [
            // Running: the two instances and the unrelated scripts, never the base.
            "rc-service": "case \"$1 $2\" in \"dockz-ext.tailscale status\"|\"dockz-extra status\"|\"other.one status\") exit 0;; *\" status\") exit 1;; esac\necho \"$1\" >> '\(log.path)'\n",
            "setsid": "\"$@\"\n",
        ]
        for (name, body) in stubs {
            let file = bin.appendingPathComponent(name)
            FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n\(body)".utf8))
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
        shell.arguments = ["-c", "changed_services=' dockz-ext'\n" + GuestRootfsSync.restartScript(initDirectory: initDirectory.path)]
        try? shell.run()
        shell.waitUntilExit()
        // The restarts run detached, after "sleep 1" (as in the guest).
        let deadline = Date().addingTimeInterval(5)
        var restarted: [String] = []
        repeat {
            Thread.sleep(forTimeInterval: 0.3)
            restarted = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        } while restarted.isEmpty && Date() < deadline
        Thread.sleep(forTimeInterval: 0.5)
        restarted = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        expectEqual(restarted.sorted(), ["dockz-ext.tailscale"],
                    "guest sync: a changed multiplexed script restarts its running instances only")
    }
}
