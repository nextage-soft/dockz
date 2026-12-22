import Foundation

/// Tailscale extension: node ports for joined containers, what to change in
/// the VM, reading the VM's state, and the guest fence script itself.
extension TestRunner {
    static func tailscale() {
        tailscalePlan()
        tailscaleChanges()
        tailscaleGuestState()
        tailscaleScripts()
        tailscaleFence()
        tailscaleServiceConfSync()
    }

    /// The status script under /bin/sh with a stub rc-service: an old
    /// service.conf is replaced and the service restarted once, an up to date
    /// one is left alone (a restart drops the tailnet for a moment).
    private static func tailscaleServiceConfSync() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-conf-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ext = root.appendingPathComponent("ext"), initDirectory = root.appendingPathComponent("init.d")
        let bin = root.appendingPathComponent("bin"), log = root.appendingPathComponent("log")
        let folder = ext.appendingPathComponent("tailscale")
        for directory in [folder.appendingPathComponent("versions/1.0"), initDirectory, bin] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("current").path,
                                                    withDestinationPath: "versions/1.0")
        FileManager.default.createFile(atPath: folder.appendingPathComponent("service.conf").path,
                                       contents: Data("EXT_COMMAND='tailscaled'\nEXT_ARGS='--tun=userspace-networking'\n".utf8))
        FileManager.default.createFile(atPath: initDirectory.appendingPathComponent("dockz-ext.tailscale").path,
                                       contents: Data())
        let stub = bin.appendingPathComponent("rc-service")
        FileManager.default.createFile(atPath: stub.path, contents: Data(
            "#!/bin/sh\n[ \"$2\" = status ] && exit 0\necho \"$1 $2\" >> '\(log.path)'\n".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let script = ExtensionGuestScripts.status([ExtensionCatalog.tailscale])
            .replacingOccurrences(of: ExtensionCatalog.guestRoot, with: ext.path)
            .replacingOccurrences(of: "/etc/init.d/", with: initDirectory.path + "/")
        func run() -> String {
            let pipe = Pipe()
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
            shell.arguments = ["-c", script]
            shell.standardOutput = pipe
            try? shell.run()
            shell.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }
        let first = run()
        let conf = try? String(contentsOf: folder.appendingPathComponent("service.conf"), encoding: .utf8)
        // The test moved the guest root, inside the conf too.
        expectEqual(conf, ExtensionGuestScripts.serviceConf(ExtensionCatalog.tailscale.service!)
                        .replacingOccurrences(of: ExtensionCatalog.guestRoot, with: ext.path),
                    "service.conf sync: an old conf is replaced with the app's")
        expectEqual(ExtensionGuestScripts.parseStatus(first)["tailscale"]?.version, "1.0",
                    "service.conf sync: status still reported")
        _ = run()
        let restarts = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
        expectEqual(restarts, ["dockz-ext.tailscale restart"],
                    "service.conf sync: restarted once for a change, not again when up to date")
    }

    static func joinedContainer(_ name: String, ip: String?, ports: [Int], host: Bool = false,
                                        running: Bool = true, labels: [String: String] = [:]) -> ContainerSummary {
        var dict: [String: Any] = [
            "Id": name + "-id", "Names": ["/" + name], "Image": "x", "ImageID": "sha256:x",
            "State": running ? "running" : "exited", "Status": "", "Labels": labels, "Created": 0,
            "Ports": ports.map { ["PrivatePort": $0, "Type": "tcp"] } + [["PrivatePort": 53, "Type": "udp"]],
            "HostConfig": ["NetworkMode": host ? "host" : "bridge"],
        ]
        if let ip { dict["NetworkSettings"] = ["Networks": ["bridge": ["IPAddress": ip]]] }
        return ContainerSummary(dict: dict)!
    }

    static func target(_ container: ContainerSummary, ports: [Int]? = nil) -> ExtensionJoinModel.Target {
        .init(containerID: container.id, key: ExtensionJoinModel.key(for: container), ports: ports)
    }

    private static func tailscalePlan() {
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80, 443])
        let api = joinedContainer("api", ip: "172.17.0.3", ports: [80])
        let net = joinedContainer("hostnet", ip: nil, ports: [], host: true)
        expectEqual(web.privateTCPPorts, [80, 443], "container: declared TCP ports read, UDP left out")
        expectEqual(web.addressInVM, "172.17.0.2", "container: address on its network")
        expectEqual(net.addressInVM, "127.0.0.1", "container: host network reached on the VM itself")

        let first = TailscaleJoinPlan.make(targets: [target(api), target(web)], containers: [web, api], previous: [:])
        let byKey = Dictionary(first.forwards.map { ("\($0.containerName):\($0.containerPort)", $0.nodePort) },
                               uniquingKeysWith: { a, _ in a })
        expectEqual(byKey["api:80"], 80, "tailscale plan: first container keeps its own port")
        expectEqual(byKey["web:80"], TailscaleJoinPlan.firstSparePort, "tailscale plan: a taken port moves to a spare one")
        expectEqual(byKey["web:443"], 443, "tailscale plan: free ports stay as they are")
        expectEqual(first.fence, ["172.17.0.2", "172.17.0.3", "tcp/80", "tcp/443", "tcp/\(TailscaleJoinPlan.firstSparePort)"],
                    "tailscale plan: fence lets the joined addresses out and the node ports in")
        expect(first.forwards.contains { $0.destination == "172.17.0.2:443" }, "tailscale plan: serve targets the container address")

        // Given ports are kept, even when a newcomer would have had them.
        let newcomer = joinedContainer("aaa", ip: "172.17.0.4", ports: [80])
        let second = TailscaleJoinPlan.make(targets: [target(newcomer), target(api), target(web)],
                                            containers: [newcomer, web, api], previous: first.assignments)
        let again = Dictionary(second.forwards.map { ("\($0.containerName):\($0.containerPort)", $0.nodePort) },
                               uniquingKeysWith: { a, _ in a })
        expectEqual(again["api:80"], 80, "tailscale plan: a given port survives a newcomer")
        expectEqual(again["web:80"], TailscaleJoinPlan.firstSparePort, "tailscale plan: a spare port is kept too")
        expectEqual(again["aaa:80"], TailscaleJoinPlan.firstSparePort + 1, "tailscale plan: the newcomer gets the next spare")

        // A stopped container is left out but keeps its ports for later.
        let third = TailscaleJoinPlan.make(targets: [target(web)], containers: [web, api], previous: second.assignments)
        expect(!third.forwards.contains { $0.containerName == "api" }, "tailscale plan: a stopped container is not served")
        expectEqual(third.assignments["container:api"], ["80": 80], "tailscale plan: a stopped container keeps its ports")

        let chosen = TailscaleJoinPlan.make(targets: [target(web, ports: [443]), target(net, ports: [5432])],
                                            containers: [web, net], previous: [:])
        expectEqual(chosen.forwards.map(\.nodePort).sorted(), [443, 5432], "tailscale plan: only the chosen ports")
        expectEqual(chosen.fence, ["host", "172.17.0.2", "tcp/443", "tcp/5432"],
                    "tailscale plan: a host-network container opens the VM's way out")
        var publishedDict: [String: Any] = [
            "Id": "pub-id", "Names": ["/pub"], "Image": "x", "ImageID": "sha256:x", "State": "running", "Status": "",
            "Labels": [String: String](), "Created": 0,
            "Ports": [["PrivatePort": 80, "PublicPort": 443, "Type": "tcp"]],
        ]
        publishedDict["HostConfig"] = ["NetworkMode": "bridge"]
        let published = ContainerSummary(dict: publishedDict)!
        let avoided = TailscaleJoinPlan.make(targets: [target(web)], containers: [web, published],
                                             previous: ["container:web": ["443": 443]])
        expect(!avoided.forwards.contains { $0.nodePort == 443 },
               "tailscale plan: a port Docker publishes in the VM is never a node port, even one given before")
        expect(chosen.forwards.contains { $0.destination == "127.0.0.1:5432" }, "tailscale plan: host network served on loopback")
        expectEqual(TailscaleJoinPlan.make(targets: [], containers: [web], previous: [:]).fence, [],
                    "tailscale plan: nothing joined, nothing let out")
    }

    private static func tailscaleChanges() {
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        let plan = TailscaleJoinPlan.make(targets: [target(web)], containers: [web], previous: [:])
        let fence = ["172.17.0.2", "tcp/80"]
        let same = TailscaleJoinPlan.changes(wanted: plan, serving: [80: "172.17.0.2:80"], fence: fence,
                                             signedIn: true)
        expect(same.isEmpty, "tailscale changes: nothing to do when the VM already matches")
        let moved = TailscaleJoinPlan.changes(wanted: plan, serving: [80: "172.17.0.9:80", 81: "172.17.0.5:81"],
                                              fence: fence, signedIn: true)
        expectEqual(moved.stop, [80, 81], "tailscale changes: a moved container and a left one are stopped")
        expectEqual(moved.start.map(\.nodePort), [80], "tailscale changes: the moved one starts again")
        let signedOut = TailscaleJoinPlan.changes(wanted: plan, serving: [:], fence: nil, signedIn: false)
        expect(signedOut.stop.isEmpty && signedOut.start.isEmpty, "tailscale changes: serve left alone until signed in")
        expectEqual(signedOut.fence, fence, "tailscale changes: the fence is kept even when signed out")
        let rebooted = TailscaleJoinPlan.changes(wanted: plan, serving: [80: "172.17.0.2:80"], fence: [], signedIn: true)
        expectEqual(rebooted.fence, fence, "tailscale changes: a fence that lost its list gets it back")
    }

    private static func tailscaleGuestState() {
        let output = """
        DOCKZ-TS-STATUS-BEGIN
        {"BackendState":"Running","AuthURL":"","CurrentTailnet":{"Name":"team.example"},
         "Self":{"DNSName":"dockz-mac.tail1234.ts.net.","TailscaleIPs":["100.64.0.7","fd7a:115c:a1e0::7"]}}
        DOCKZ-TS-STATUS-END
        DOCKZ-TS-STATUS-SERVE-BEGIN
        {"TCP":{"8080":{"TCPForward":"172.17.0.2:80"},"443":{"HTTPS":true}}}
        DOCKZ-TS-STATUS-SERVE-END
        DOCKZ-TS-STATUS-FENCE 172.17.0.2 host
        """
        let state = TailscaleExtension.parseGuestState(output)
        expectEqual(state.status?.isRunning, true, "tailscale state: signed in read")
        expectEqual(state.status?.dnsName, "dockz-mac.tail1234.ts.net", "tailscale state: node name without the dot")
        expectEqual(state.status?.ipv4, "100.64.0.7", "tailscale state: 100.x address")
        expectEqual(state.status?.tailnet, "team.example", "tailscale state: tailnet name")
        expectEqual(state.serving, [8080: "172.17.0.2:80"], "tailscale state: TCP forwards only")
        expectEqual(state.fence, ["172.17.0.2", "host"], "tailscale state: fence list")
        expectEqual(state.status?.address(port: 8080), "dockz-mac.tail1234.ts.net:8080", "tailscale state: shared address")

        let fresh = TailscaleExtension.parseGuestState("""
        DOCKZ-TS-STATUS-BEGIN
        {"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/abc","Self":{"DNSName":""}}
        DOCKZ-TS-STATUS-END
        DOCKZ-TS-STATUS-SERVE-BEGIN
        {}
        DOCKZ-TS-STATUS-SERVE-END
        DOCKZ-TS-STATUS-FENCE none
        """)
        expectEqual(fresh.status?.needsLogin, true, "tailscale state: needs sign-in")
        expectEqual(fresh.status?.authURL, "https://login.tailscale.com/a/abc", "tailscale state: sign-in URL")
        expectEqual(fresh.status?.dnsName, nil, "tailscale state: empty name is none")
        expect(fresh.fence == nil, "tailscale state: never-applied fence is told apart from an empty one")
        expectEqual(TailscaleExtension.parseGuestState("DOCKZ-TS-STATUS-FENCE ").fence, [],
                    "tailscale state: empty fence list")
        expect(TailscaleExtension.parseGuestState("garbage").status == nil, "tailscale state: garbage tolerated")
    }

    private static func tailscaleScripts() {
        expectEqual(TailscaleExtension.hostname(forMacName: "Zoë's MacBook Pro"), "dockz-zoe-s-macbook-pro",
                    "tailscale hostname: a DNS label from the Mac name")
        expectEqual(TailscaleExtension.hostname(forMacName: "!!!"), "dockz", "tailscale hostname: nothing usable")
        let signIn = TailscaleExtension.signInScript(hostname: "dockz-mac")
        expect(signIn.contains("--accept-dns=false"), "tailscale sign-in: the VM keeps its own DNS")
        expect(signIn.contains("--netfilter-mode=off"), "tailscale sign-in: Tailscale's own firewall rules stay off")
        expect(signIn.contains("setsid") && signIn.contains("</dev/null"), "tailscale sign-in: runs detached from the session")
        expect(!signIn.contains("--login-server"), "tailscale sign-in: Tailscale's own servers by default")
        expect(TailscaleExtension.signInScript(hostname: "h", loginServer: "https://hs.example.com")
                .contains("--login-server=https://hs.example.com"), "tailscale sign-in: Headscale server passed on")
        for (url, ok) in [("https://hs.example.com", true), ("http://10.0.0.5:8080", true),
                          ("https://hs.example.com/path", true), ("hs.example.com", false),
                          ("https://hs.example.com;reboot", false), ("ftp://hs.example.com", false),
                          ("https://a b.com", false), ("https://hs.example.com?x=1", false)] {
            expectEqual(TailscaleExtension.isValidLoginServer(url), ok, "tailscale login server: \(url)")
        }

        let changes = TailscaleJoinPlan.Changes(
            stop: [81],
            start: [.init(nodePort: 80, key: "k", containerName: "web", containerPort: 80, destination: "172.17.0.2:80")],
            fence: ["172.17.0.2"])
        let script = TailscaleExtension.applyScript(changes)
        expect(script.contains("serve --tcp=81 off"), "tailscale apply: stops a forward")
        expect(script.contains("serve --bg --tcp=80 'tcp://172.17.0.2:80'"), "tailscale apply: starts a forward")
        expect(script.contains("dockz-ext-fence 'tailscale0' '172.17.0.2'"), "tailscale apply: applies the fence")
        let failed = TailscaleExtension.failedForwards(in: "DOCKZ-TS-SERVED 80\nDOCKZ-TS-SERVE-FAILED 443 error: nope\n")
        expectEqual(failed.map(\.port), [443], "tailscale apply: failed forwards read back")
        expectEqual(failed.first?.reason, "error: nope", "tailscale apply: serve's own error kept")

        let conf = ExtensionGuestScripts.serviceConf(ExtensionCatalog.tailscale.service!)
        expect(conf.contains("EXT_FENCE='tailscale0'"), "tailscale service: fenced interface named in service.conf")
        expect(conf.contains("--tun=tailscale0") && conf.contains("EXT_MODULES='tun'"),
               "tailscale service: kernel networking with the tun module")
    }

    /// Runs the guest fence script under /bin/sh with stub iptables tools.
    private static func tailscaleFence() {
        guard let script = ImageBuilderCLI.locateGuestDirectory()?
            .appendingPathComponent("rootfs/usr/local/bin/dockz-ext-fence") else {
            expect(false, "fence: guest script found")
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-fence-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin"), state = root.appendingPathComponent("state")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("log").path
        for tool in ["iptables", "ip6tables"] {
            let calls = "echo \"\(tool) $*\" >> '\(log)'\ncase \"$1\" in -S) exit 0;; -C) exit 1;; -D) exit 1;; esac\nexit 0\n"
            let restore = "echo \"== \(tool)-restore $*\" >> '\(log)'\ncat >> '\(log)'\n"
            for (name, body) in [(tool, calls), ("\(tool)-restore", restore)] {
                let file = bin.appendingPathComponent(name)
                FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n\(body)".utf8))
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        func run(_ arguments: [String]) -> String {
            try? FileManager.default.removeItem(atPath: log)
            let pipe = Pipe()
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.environment = ["PATH": "\(bin.path):/usr/bin:/bin", "DOCKZ_FENCE_STATE": state.path]
            shell.arguments = [script.path] + arguments
            shell.standardOutput = pipe
            try? shell.run()
            shell.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out + ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
        }

        let applied = run(["tailscale0", "172.17.0.2", "tcp/8080"])
        expect(applied.contains("DOCKZ-FENCE-OK"), "fence: applies")
        expect(applied.contains("-A DOCKZ-FWD-tailscale0 -o tailscale0 -s 172.17.0.2/32 -j RETURN"),
               "fence: a joined address goes out")
        expect(applied.contains("-A DOCKZ-FWD-tailscale0 -o tailscale0 -j REJECT"), "fence: everyone else is refused")
        expect(applied.contains("-A DOCKZ-FWD-tailscale0 -i tailscale0 -j DROP"), "fence: nothing comes in to containers")
        expect(applied.contains("-A DOCKZ-IN-tailscale0 -i tailscale0 -j DROP"), "fence: nothing else comes in to the VM")
        expect(applied.contains("-A DOCKZ-IN-tailscale0 -i tailscale0 -p tcp -m tcp --dport 8080 -j RETURN"),
               "fence: a served port comes in to the VM")
        expect(applied.contains("iptables -N DOCKER-USER") && applied.contains("iptables -I FORWARD 1 -j DOCKER-USER"),
               "fence: DOCKER-USER made and hooked first when Docker has not made it yet")
        expect(applied.contains("-A DOCKZ-OUT-tailscale0 -o tailscale0 -j REJECT"), "fence: the VM does not go out")
        expect(applied.contains("iptables -I DOCKER-USER 1 -j DOCKZ-FWD-tailscale0"),
               "fence: hooked into DOCKER-USER, ahead of Docker's accepts")
        expect(applied.contains("== iptables-restore --noflush") && applied.contains("== ip6tables-restore --noflush"),
               "fence: each table replaced in one restore, IPv6 too")
        let v6 = applied.components(separatedBy: "== ip6tables-restore").last ?? ""
        expect(!v6.contains("172.17.0.2"), "fence: IPv4 addresses stay out of the IPv6 rules")
        expectEqual((try? String(contentsOf: state.appendingPathComponent("tailscale0"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), "172.17.0.2 tcp/8080", "fence: list remembered for a restart")
        expect(run(["--check", "tailscale0"]).hasPrefix("broken"), "fence: check fails when the hooks are not first")

        let reapplied = run(["--reapply", "tailscale0"])
        expect(reapplied.contains("-s 172.17.0.2/32"), "fence: a service restart gets the same list back")
        let host = run(["tailscale0", "host"])
        expect(!host.contains("-A DOCKZ-OUT-tailscale0 -o tailscale0 -j REJECT"),
               "fence: a joined host-network container lets the VM out")
        for (bad, label) in [(["tailscale0", "1.2.3.4;reboot"], "address"), (["Bad If"], "interface"),
                             (["tailscale0", "tcp/70000"], "port"), (["tailscale0", "tcp/8x"], "port text")] {
            let out = run(bad)
            expect(out.contains("DOCKZ-FENCE-ERR") && !out.contains("-restore"), "fence: bad \(label) refused before any change")
        }
        let removed = run(["--remove", "tailscale0"])
        expect(removed.contains("iptables -X DOCKZ-FWD-tailscale0") && removed.contains("ip6tables -X DOCKZ-IN-tailscale0"),
               "fence: removed with its chains")
        expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("tailscale0").path),
               "fence: remembered list removed")
    }
}
