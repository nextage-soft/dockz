import Foundation

/// The sign-in and Quick scripts under /bin/sh, with a fake cloudflared,
/// a fake socat and a stub setsid (macOS has none): processes start
/// detached with their pid in a pidfile, and stop by that pid. Quick
/// slots under sh: test-runner-cloudflare-quick-under-shell.swift.
extension TestRunner {
    /// A temporary guest: extension folder, tmpfs folder and a bin folder
    /// with the stubs, plus the scripts' paths moved into it.
    struct FakeGuest {
        let root: URL
        var ext: URL { root.appendingPathComponent("ext") }
        var run: URL { root.appendingPathComponent("run") }
        var bin: URL { root.appendingPathComponent("bin") }

        init(_ name: String) {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-\(name)-\(getpid())")
            let program = ext.appendingPathComponent("cloudflared/current")
            for directory in [program, run, bin] {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            // Login prints the sign-in URL and waits. A quick tunnel prints
            // its arguments and an address named after its pid.
            write(program.appendingPathComponent("cloudflared"), """
            #!/bin/sh
            if [ "$2" = login ]; then
              echo "Please open the following URL and log in with your Cloudflare account:" >&2
              echo "https://dash.cloudflare.com/argotunnel?aud=&callback=x" >&2
              echo "home $HOME" >&2
            else
              echo "args $*" >&2
              echo "INF Requesting new quick Tunnel on https://api.trycloudflare.com..." >&2
              echo "INF |  https://quick-$$.trycloudflare.com  |" >&2
            fi
            exec sleep 30
            """)
            write(bin.appendingPathComponent("setsid"), "#!/bin/sh\nexec \"$@\"\n")
            // A relay prints its arguments and waits.
            write(bin.appendingPathComponent("socat"), "#!/bin/sh\necho \"args $*\" >&2\nexec sleep 30\n")
        }

        private func write(_ url: URL, _ text: String) {
            FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8))
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        func moved(_ path: String) -> String {
            path.replacingOccurrences(of: CloudflareExtension.runDirectory, with: run.path)
                .replacingOccurrences(of: ExtensionCatalog.guestRoot, with: ext.path)
        }

        @discardableResult
        func sh(_ script: String) -> String {
            let pipe = Pipe()
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
            shell.arguments = ["-c", moved(script)]
            shell.standardOutput = pipe
            try? shell.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        }

        func read(_ path: String) -> String {
            (try? String(contentsOfFile: moved(path), encoding: .utf8)) ?? ""
        }

        /// The pid in a pidfile once it shows up and the log has `text`.
        func started(pidfile: String, log: String, showing text: String) -> pid_t? {
            for _ in 0..<60 {
                if let pid = pid_t(read(pidfile).trimmingCharacters(in: .whitespacesAndNewlines)),
                   read(log).contains(text) { return pid }
                usleep(50_000)
            }
            return nil
        }
    }

    static func isAlive(_ pid: pid_t?) -> Bool {
        guard let pid else { return false }
        return kill(pid, 0) == 0
    }

    /// Gone within 3 s (a killed process waits a moment to be reaped).
    static func ended(_ pid: pid_t?) -> Bool {
        for _ in 0..<60 {
            if !isAlive(pid) { return true }
            usleep(50_000)
        }
        return false
    }

    static func cloudflareLoginUnderShell() {
        let guest = FakeGuest("cf-login")
        var pids: [pid_t?] = []
        defer {
            for case let pid? in pids { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: guest.root)
        }
        let freshCert = "\(CloudflareExtension.loginHome)/.cloudflared/cert.pem"
        let oldCert = testCert(["zoneID": testZoneID, "accountID": testAccountID, "apiToken": "old"])
        try? FileManager.default.createDirectory(atPath: guest.moved("\(CloudflareExtension.loginHome)/.cloudflared"),
                                                 withIntermediateDirectories: true)
        for file in [freshCert, CloudflareExtension.certFile] {
            FileManager.default.createFile(atPath: guest.moved(file), contents: Data(oldCert.utf8))
        }
        let output = guest.sh(CloudflareExtension.loginScript)
        let pid = guest.started(pidfile: CloudflareExtension.loginPidfile, log: CloudflareExtension.loginLog,
                                showing: "home")
        pids.append(pid)
        expect(output.contains("DOCKZ-CF-LOGIN-STARTED") && isAlive(pid), "login under sh: started, pid in its pidfile")
        expect(!FileManager.default.fileExists(atPath: guest.moved(freshCert))
               && !FileManager.default.fileExists(atPath: guest.moved(CloudflareExtension.certFile)),
               "login under sh: certs of an earlier sign-in deleted")
        expect(guest.read(CloudflareExtension.loginLog).contains("home \(guest.moved(CloudflareExtension.loginHome))"),
               "login under sh: cloudflared runs with HOME in the extension state")
        let waiting = CloudflareExtension.parseLoginPoll(guest.sh(CloudflareExtension.loginPollScript))
        expect(waiting.running && !waiting.certReady && waiting.url != nil, "login under sh: waiting, URL read")

        let newCert = testCert(["zoneID": testZoneID, "accountID": testAccountID, "apiToken": "new"])
        FileManager.default.createFile(atPath: guest.moved(freshCert), contents: Data(newCert.utf8))
        let done = CloudflareExtension.parseLoginPoll(guest.sh(CloudflareExtension.loginPollScript))
        let mode = (try? FileManager.default.attributesOfItem(atPath: guest.moved(CloudflareExtension.certFile)))?[.posixPermissions]
            as? Int
        expect(done.certReady && mode == 0o600 && !FileManager.default.fileExists(atPath: guest.moved(freshCert)),
               "login under sh: the new cert.pem kept in state, readable by root only")
        expectEqual(CloudflareExtension.parseCertRead(guest.sh(CloudflareExtension.readCertScript)),
                    .found(.init(zoneID: testZoneID, accountID: testAccountID, apiToken: "new")),
                    "login under sh: the kept cert read back")
        guest.sh(CloudflareExtension.cancelLoginScript)
        expect(ended(pid) && guest.read(CloudflareExtension.loginPidfile).isEmpty,
               "login under sh: cancel stops it by its pidfile")
    }
}
