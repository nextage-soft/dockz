import Foundation

/// The guest's own stop and boot steps. Each script runs under /bin/sh with
/// stub commands and its absolute guest paths pointed at a temporary folder,
/// so these check what the script does, not only what it says.
extension TestRunner {
    static func guestStopAndBoot() {
        guard let guest = ImageBuilderCLI.locateGuestDirectory() else {
            expect(false, "guest stop/boot: guest/ directory found")
            return
        }
        let rootfs = guest.appendingPathComponent("rootfs", isDirectory: true)
        func text(_ path: String) -> String {
            (try? String(contentsOf: rootfs.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        agentStopEndsRelayChildrenOnlyWhenGoingDown(text("etc/init.d/dockz-agent"))
        resizeRunsOnlyWhenTheDiskGrew(text("etc/init.d/dockz-resize"))

        // Boot settings: every interface brought up by DHCP skips duplicate
        // address detection, and the clock is not written back on shutdown.
        let interfaces = text("etc/network/interfaces").split(separator: "\n")
            .map { $0.split(separator: " ").map(String.init) }
            .filter { $0.count >= 4 && $0[0] == "iface" && $0[3] == "dhcp" }.map { $0[1] }
        let sysctlPath = "etc/sysctl.d/dockz-no-duplicate-address-detection.conf"
        let sysctl = text(sysctlPath)
        expect(!interfaces.isEmpty, "guest boot: interfaces file names a DHCP interface")
        for name in interfaces {
            expect(sysctl.contains("net.ipv6.conf.\(name).accept_dad = 0"),
                   "guest boot: \(name) skips duplicate address detection")
        }
        expect(text("etc/conf.d/hwclock").contains("clock_systohc=\"NO\""), "guest stop: clock not written back")
        let synced = GuestRootfsSync.bundledFiles(rootfs: rootfs).map(\.path)
        expect(synced.contains(sysctlPath) && synced.contains("etc/conf.d/hwclock")
               && synced.contains("usr/local/bin/dockz-poweroff"),
               "guest stop/boot: settings reach existing VMs")
    }

    /// The relay children are what kept dockerd waiting 5 s at shutdown. A
    /// plain restart must leave them, or a live agent update cuts every open
    /// forwarded connection.
    private static func agentStopEndsRelayChildrenOnlyWhenGoingDown(_ agent: String) {
        let root = stubRoot("agent-stop")
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, pid) in [("proxy", "101"), ("ports", "105"), ("shell", "not-a-pid")] {
            FileManager.default.createFile(atPath: root.appendingPathComponent("dockz-\(name).pid").path,
                                           contents: Data(pid.utf8))
        }
        let script = agent.replacingOccurrences(of: "/run/dockz-", with: "\(root.path)/dockz-")
        let stubs = ["pkill": "echo \"pkill $*\"", "start-stop-daemon": "echo \"stop $3\""]
        for goingDown in ["YES", "NO"] {
            let out = runStubbed(script + "\nRC_GOINGDOWN=\(goingDown)\nstop\n", stubs: stubs, root: root)
            let kills = out.filter { $0.hasPrefix("pkill") }
            expectEqual(kills, goingDown == "YES" ? ["pkill -TERM -P 101", "pkill -TERM -P 105"] : [],
                        "dockz-agent stop: relay children ended \(goingDown == "YES" ? "when going down" : "never on a restart")")
            expectEqual(out.filter { $0.hasPrefix("stop ") }.count, 6, "dockz-agent stop: every listener stopped (\(goingDown))")
        }
    }

    /// Growing rewrites the partition table, so it runs only when the disk
    /// is bigger than last time, and a failed grow is tried again next boot.
    private static func resizeRunsOnlyWhenTheDiskGrew(_ resize: String) {
        let root = stubRoot("resize")
        defer { try? FileManager.default.removeItem(at: root) }
        let size = root.appendingPathComponent("size"), mark = root.appendingPathComponent("state/grown")
        let script = resize
            .replacingOccurrences(of: "/sys/block/vda/size", with: size.path)
            .replacingOccurrences(of: "/var/lib/dockz/root-grown-to-sectors", with: mark.path)
        let stubs = ["sfdisk": "cat >/dev/null; echo sfdisk", "partx": "true",
                     "resize2fs": "echo resize2fs; exit ${RESIZE_RC:-0}"]
        func boot(disk: String, resizeFails: Bool = false) -> (grew: Bool, mark: String?) {
            try? Data(disk.utf8).write(to: size)
            let out = runStubbed(script + "\nexport RESIZE_RC=\(resizeFails ? 1 : 0)\nstart\n", stubs: stubs, root: root)
            let marked = try? String(contentsOf: mark, encoding: .utf8)
            return (out.contains("resize2fs"), marked?.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let first = boot(disk: "1000")
        expect(first.grew && first.mark == "1000", "dockz-resize: first boot grows and remembers the size")
        expect(!boot(disk: "1000").grew, "dockz-resize: same disk size skips the partition rewrite")
        let failed = boot(disk: "2000", resizeFails: true)
        expect(failed.grew && failed.mark == "1000", "dockz-resize: a bigger disk grows, a failed grow is not remembered")
        expect(boot(disk: "2000").grew, "dockz-resize: the failed grow runs again next boot")
    }

    private static func stubRoot(_ name: String) -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-\(name)-\(getpid())")
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        return root
    }

    /// Runs `script` under /bin/sh with OpenRC's helpers stubbed and each of
    /// `stubs` as a command on PATH. Returns the output lines.
    private static func runStubbed(_ script: String, stubs: [String: String], root: URL) -> [String] {
        let bin = root.appendingPathComponent("bin")
        for (name, body) in stubs {
            let file = bin.appendingPathComponent(name)
            FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n\(body)\n".utf8))
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let openrc = """
            ebegin() { :; }
            eend() { :; }
            yesno() { case "$1" in [Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|[Oo][Nn]|1) return 0;; *) return 1;; esac; }

            """
        let shell = Process(), pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
        shell.arguments = ["-c", openrc + script]
        // An empty stdin: a stub that reads it (sfdisk's) must not wait on
        // the test runner's own.
        shell.standardInput = FileHandle.nullDevice
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        try? shell.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}
