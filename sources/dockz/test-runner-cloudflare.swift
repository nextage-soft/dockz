import Foundation

/// Cloudflare Tunnel extension: public hostnames for joined containers, the
/// tunnel's ingress, DNS changes, what the API returns, probing ports, and
/// the guest side of a service that waits for its token.
extension TestRunner {
    static func cloudflare() {
        cloudflareRoutePlan()
        cloudflareDNS()
        cloudflareAPIParsing()
        cloudflareGuestScripts()
        cloudflareServiceWaitsForToken()
        cloudflareSignInAndQuick()
        extensionJoinPending()
    }

    private static func cloudflareRoutePlan() {
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80, 443, 5432])
        let api = joinedContainer("api", ip: "172.17.0.3", ports: [3000])
        let zone = "acme.com"

        // Nothing probed yet: the default (lowest web port) waits for probes.
        let unknown = CloudflareRoutePlan.make(targets: [target(web)], containers: [web], previous: [:],
                                               schemes: [:], zone: zone)
        expect(unknown.ingress.isEmpty, "cloudflare plan: the default port waits until probed")
        expectEqual(Set(unknown.probe.map(\.port)), [80, 443, 5432], "cloudflare plan: declared ports probed")

        let schemes: [String: [Int: PortScheme]] = [web.id: [80: .none, 443: .https, 5432: .none],
                                                    api.id: [3000: .http]]
        let first = CloudflareRoutePlan.make(targets: [target(web), target(api)], containers: [web, api],
                                             previous: [:], schemes: schemes, zone: zone)
        expectEqual(first.ingress, [
            .init(hostname: "api.acme.com", service: "http://172.17.0.3:3000", noTLSVerify: false),
            .init(hostname: "web.acme.com", service: "https://172.17.0.2:443", noTLSVerify: true),
        ], "cloudflare plan: one port by default, the lowest that speaks HTTP, HTTPS kept as HTTPS")
        expect(first.probe.isEmpty, "cloudflare plan: nothing left to probe")

        // Picked ports: each gets a name, the first the bare container name.
        let picked = CloudflareRoutePlan.make(targets: [target(web, ports: [443, 80])], containers: [web],
                                              previous: first.routes, schemes: schemes, zone: zone)
        expectEqual(picked.ingress.map(\.hostname), ["web-80.acme.com", "web.acme.com"],
                    "cloudflare plan: a given name is kept, a second port gets <name>-<port>")
        expectEqual(picked.routes["container:web"]?["443"]?.label, "web", "cloudflare plan: routes remembered")

        // A name in use by another container gets a number.
        let twin = joinedContainer("web_", ip: "172.17.0.9", ports: [8080])
        let clash = CloudflareRoutePlan.make(targets: [target(twin)], containers: [twin], previous: first.routes,
                                             schemes: [twin.id: [8080: .http]], zone: zone)
        expectEqual(clash.ingress.map(\.hostname), ["web-2.acme.com"], "cloudflare plan: names never collide")

        // Stopped: not served, its names kept for later.
        let stopped = joinedContainer("web", ip: "172.17.0.2", ports: [80, 443], running: false)
        let later = CloudflareRoutePlan.make(targets: [target(stopped)], containers: [stopped], previous: first.routes,
                                             schemes: schemes, zone: zone)
        expect(later.ingress.isEmpty && later.routes == first.routes, "cloudflare plan: a stopped container keeps its name")

        expectEqual(CloudflareRoutePlan.dnsLabel("My_App.Web--1"), "my-app-web-1", "dns label: cleaned")
        expectEqual(CloudflareRoutePlan.dnsLabel("___"), "app", "dns label: never empty")
        expectEqual(CloudflareRoutePlan.dnsLabel(String(repeating: "a", count: 80)).count, 63, "dns label: at most 63")
        expect(CloudflareRoutePlan.isValidLabel("api-2") && !CloudflareRoutePlan.isValidLabel("a.b")
               && !CloudflareRoutePlan.isValidLabel("-a"), "dns label: user names checked")
    }

    private static func cloudflareDNS() {
        let ingress: [CloudflareRoutePlan.IngressRule] = [
            .init(hostname: "a.acme.com", service: "http://172.17.0.2:80", noTLSVerify: false),
            .init(hostname: "b.acme.com", service: "http://172.17.0.3:80", noTLSVerify: false),
        ]
        let existing = [CloudflareAPIClient.DNSRecord(id: "1", name: "b.acme.com"),
                        CloudflareAPIClient.DNSRecord(id: "2", name: "old.acme.com")]
        let changes = CloudflareRoutePlan.dnsChanges(ingress: ingress, existing: existing)
        expectEqual(changes.create, ["a.acme.com"], "cloudflare dns: missing record added")
        expectEqual(changes.delete.map(\.id), ["2"], "cloudflare dns: record nobody uses deleted")
    }

    private static func cloudflareAPIParsing() {
        let tunnel = "6FF42AE2-765D-4ADF-8112-31C55C1551EF"
        let records: [[String: Any]] = [
            ["id": "1", "type": "CNAME", "name": "Web.acme.com", "content": "6ff42ae2-765d-4adf-8112-31c55c1551ef.cfargotunnel.com"],
            ["id": "2", "type": "CNAME", "name": "www.acme.com", "content": "acme.pages.dev"],
            ["id": "3", "type": "A", "name": "acme.com", "content": "192.0.2.1"],
        ]
        expectEqual(CloudflareAPIClient.parseTunnelRecords(records, tunnel: tunnel),
                    [.init(id: "1", name: "web.acme.com")],
                    "cloudflare api: only records pointing at DockZ's tunnel count, whatever the filter returned")
        let ok = Data(#"{"success":true,"errors":[],"result":{"id":"z"}}"#.utf8)
        expectEqual(((try? CloudflareAPIClient.parseEnvelope(ok, status: 200)) as? [String: Any])?["id"] as? String, "z",
                    "cloudflare api: result read")
        let refused = Data(#"{"success":false,"errors":[{"code":81053,"message":"Record already exists."}]}"#.utf8)
        do {
            _ = try CloudflareAPIClient.parseEnvelope(refused, status: 400)
            expect(false, "cloudflare api: an error is thrown")
        } catch let error as CloudflareAPIClient.APIError {
            expectEqual(error.message, "Record already exists.", "cloudflare api: Cloudflare's message kept")
            expect(error.codes.contains(where: CloudflareAPIClient.recordExistsCodes.contains),
                   "cloudflare api: a taken name is recognised")
        } catch {
            expect(false, "cloudflare api: APIError thrown")
        }
        let zone = CloudflareAPIClient.parseZone(["id": "z1", "name": "acme.com", "account": ["id": "a1"]])
        expectEqual(zone, .init(id: "z1", name: "acme.com", accountID: "a1"), "cloudflare api: zone read")
    }

    private static func cloudflareGuestScripts() {
        let id = String(repeating: "ab", count: 32)
        let probe = CloudflareRoutePlan.Probe(containerID: id, address: "172.17.0.2", port: 443)
        let script = CloudflareExtension.probeScript([probe])
        let https = script.range(of: "https://172.17.0.2:443/"), http = script.range(of: "http://172.17.0.2:443/")
        expect(https != nil && http != nil && https!.lowerBound < http!.lowerBound,
               "cloudflare probe: HTTPS asked first, a TLS port answers plain HTTP with an error page")
        expectEqual(CloudflareExtension.parseProbes("DOCKZ-CF-PROBE \(id) 443 https\nnoise\n"), [id: [443: .https]],
                    "cloudflare probe: result read")
        expect(CloudflareExtension.isProbeSafe(probe), "cloudflare probe: a container address is fine")
        expect(!CloudflareExtension.isProbeSafe(.init(containerID: id, address: "1.2.3.4;reboot", port: 80))
               && !CloudflareExtension.isProbeSafe(.init(containerID: "x y", address: "1.2.3.4", port: 80)),
               "cloudflare probe: nothing else reaches the shell line")
        expectEqual(CloudflareExtension.parseReady("DOCKZ-CF-READY 4\n"), 4, "cloudflare ready: connections read")
        expectEqual(CloudflareExtension.parseReady("DOCKZ-CF-READY -\n"), nil, "cloudflare ready: no answer")

        let spec = ExtensionCatalog.cloudflared.service!
        let conf = ExtensionGuestScripts.serviceConf(spec)
        expect(conf.contains("EXT_REQUIRES='\(CloudflareExtension.tokenFile)'")
               && conf.contains("--no-autoupdate") && conf.contains("--token-file"),
               "cloudflare service: runs from a token file on tmpfs, never updates itself")
        let secret = "eyJzZWNyZXQiOiJ4In0="
        let provide = ExtensionGuestScripts.provide(ExtensionCatalog.cloudflared, secret: secret) ?? ""
        expect(provide.contains("umask 077") && provide.contains("printf '%s' '\(secret)' > '\(CloudflareExtension.tokenFile)'"),
               "cloudflare provide: token written private, by the shell's printf")
        expect(!conf.contains(secret), "cloudflare provide: the token is not in service.conf")
        expectEqual(ExtensionGuestScripts.provide(ExtensionCatalog.tailscale, secret: "x"), nil,
                    "provide: only for a service that needs a file")
    }

    /// The generic init script's start check under /bin/sh: without the
    /// required file the service refuses to start, with it it goes on.
    private static func cloudflareServiceWaitsForToken() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-req-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let required = root.appendingPathComponent("token")
        let initScript = ImageBuilderCLI.locateGuestDirectory()
            .flatMap { try? String(contentsOf: $0.appendingPathComponent("rootfs/etc/init.d/dockz-ext"), encoding: .utf8) }
            ?? ""
        guard let start = initScript.range(of: "start_pre() {") else {
            expect(false, "dockz-ext: start_pre found")
            return
        }
        let body = String(initScript[start.lowerBound...])
        func run() -> Int32 {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", """
            eerror() { :; }
            RC_SVCNAME=dockz-ext.cf EXT_COMMAND=sh command=/bin/sh EXT_MODULES= EXT_FENCE=
            EXT_REQUIRES='\(required.path)' ext_dir='\(root.path)' output_log='\(root.path)/log' log_limit=1000
            \(body)
            start_pre
            """]
            try? shell.run()
            shell.waitUntilExit()
            return shell.terminationStatus
        }
        expect(run() != 0, "dockz-ext: no token, no start")
        FileManager.default.createFile(atPath: required.path, contents: Data("t".utf8))
        expectEqual(run(), 0, "dockz-ext: starts once the token is there")
    }
}
