import Foundation

/// Cloudflare browser sign-in and Quick tunnels, the pure parts: reading
/// the sign-in's cert.pem and URL, the DNS route request, permission
/// refusals, records left behind, and planning Quick processes.
extension TestRunner {
    static func cloudflareSignInAndQuick() {
        cloudflareOriginCert()
        cloudflareLoginURL()
        cloudflareLoginScripts()
        cloudflareRouteAndPermissions()
        cloudflareQuickPlan()
        cloudflareQuickSlots()
        cloudflareLoginUnderShell()
        cloudflareQuickUnderShell()
    }

    static let testZoneID = "023e105f4ecef8ad9ca31a8372d0c353"
    static let testAccountID = "372e67954025e0ba6aaa6d586b9e0b59"

    /// A cert.pem as cloudflared writes it, with the older private key and
    /// certificate blocks around the token block.
    static func testCert(_ json: [String: String], surrounded: Bool = true) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys)) ?? Data()
        let body = data.base64EncodedString(options: .lineLength64Characters)
        let token = "-----BEGIN ARGO TUNNEL TOKEN-----\n\(body)\n-----END ARGO TUNNEL TOKEN-----\n"
        guard surrounded else { return token }
        return "-----BEGIN PRIVATE KEY-----\nTUlJRXZRSUJBREFO\n-----END PRIVATE KEY-----\n"
            + "-----BEGIN CERTIFICATE-----\nTUlJR0pqQ0NCUTZn\n-----END CERTIFICATE-----\n" + token
    }

    private static func cloudflareOriginCert() {
        let token = "abc_DEF-123.xyz"
        let valid = testCert(["zoneID": testZoneID, "accountID": testAccountID, "apiToken": token, "endpoint": ""])
        let cert = CloudflareExtension.parseOriginCert(valid)
        expectEqual(cert, .init(zoneID: testZoneID, accountID: testAccountID, apiToken: token),
                    "origin cert: the token block found among the others, all three fields read")
        expect(!(cert.map(String.init(describing:)) ?? token).contains(token),
               "origin cert: printing it never shows the token")
        expectEqual(CloudflareExtension.parseOriginCert(
            testCert(["zoneID": testZoneID, "accountID": testAccountID])), nil, "origin cert: no apiToken, no cert")
        expectEqual(CloudflareExtension.parseOriginCert(
            testCert(["zoneID": "../zones", "accountID": testAccountID, "apiToken": token])), nil,
                    "origin cert: an id that is not hex never reaches an API path")
        expectEqual(CloudflareExtension.parseOriginCert(
            testCert(["zoneID": testZoneID, "accountID": testAccountID, "apiToken": "a b\r\nX-Evil: 1"])), nil,
                    "origin cert: a token that would break the HTTP header is refused")
        expectEqual(CloudflareExtension.parseOriginCert(
            "-----BEGIN ARGO TUNNEL TOKEN-----\n%%%not base64%%%\n-----END ARGO TUNNEL TOKEN-----\n"), nil,
                    "origin cert: a broken block is refused")
        expectEqual(CloudflareExtension.parseOriginCert(String(valid.dropLast(40))), nil,
                    "origin cert: a cut-off block is refused")
        let found = CloudflareExtension.parseCertRead("noise\nDOCKZ-CF-CERT-BEGIN\n\(valid)\nDOCKZ-CF-CERT-END\n")
        expectEqual(found, .found(cert ?? .init(zoneID: "", accountID: "", apiToken: "")), "cert read: found")
        expectEqual(CloudflareExtension.parseCertRead("DOCKZ-CF-CERT-NONE\n"), .missing, "cert read: not in the VM")
        expectEqual(CloudflareExtension.parseCertRead("DOCKZ-CF-CERT-BEGIN\nnot a cert\nDOCKZ-CF-CERT-END\n"), .damaged,
                    "cert read: an answer that is no sign-in is not 'no answer', or signing out is refused forever")
        expectEqual(CloudflareExtension.parseCertRead(""), .unreadable, "cert read: no answer is not 'missing'")
    }

    private static func cloudflareLoginURL() {
        let good = "https://dash.cloudflare.com/argotunnel?aud=&callback=https%3A%2F%2Flogin.cloudflareaccess.org%2FAbc-12_x%3D"
        let log = """
        2026-12-21T10:00:00Z INF Cannot determine default origin certificate path.
        Please open the following URL and log in with your Cloudflare account:

        \(good)

        Leave cloudflared running to download the cert automatically.
        """
        expectEqual(CloudflareExtension.loginURL(in: log)?.absoluteString, good, "login url: read from cloudflared's output")
        for bad in ["http://dash.cloudflare.com/argotunnel?aud=x",
                    "https://dash.cloudflare.com.evil.example/argotunnel?aud=x",
                    "https://evil.example/?u=https://dash.cloudflare.com/argotunnel?aud=x",
                    "https://dash.cloudflare.com/argotunnel?aud=x\";open${IFS}/tmp/x",
                    "https://dash.cloudflare.com/argotunnel?aud='$(reboot)'",
                    "https://dash.cloudflare.com/argotunnelx?aud=x"] {
            expectEqual(CloudflareExtension.loginURL(in: "Please open:\n\(bad)\n"), nil, "login url: refused \(bad)")
        }
        let poll = CloudflareExtension.parseLoginPoll("""
        DOCKZ-CF-LOGIN-RUNNING 1
        DOCKZ-CF-LOGIN-LOG-BEGIN
        \(log)
        DOCKZ-CF-LOGIN-LOG-END
        """)
        expectEqual(poll, .init(certReady: false, running: true, url: URL(string: good)), "login poll: read")
        expectEqual(CloudflareExtension.parseLoginPoll("DOCKZ-CF-LOGIN-CERT\nDOCKZ-CF-LOGIN-RUNNING 0\n"),
                    .init(certReady: true, running: false, url: nil), "login poll: cert ready, login ended")
    }

    private static func cloudflareLoginScripts() {
        let script = CloudflareExtension.loginScript
        expect(script.contains("setsid sh -c") && script.contains("</dev/null >'\(CloudflareExtension.loginLog)' 2>&1 &"),
               "login script: detached, stdio from /dev/null and into its log, never the guest shell's socket")
        expect(script.contains("HOME='\(CloudflareExtension.loginHome)'"), "login script: cert.pem lands in the extension state")
        expect(script.contains("echo $$ > ") && script.contains(CloudflareExtension.loginPidfile),
               "login script: its pid goes to a pidfile")
        expect(script.contains(ExtensionGuestScripts.killByPidfile(CloudflareExtension.loginPidfile)),
               "login script: a login left from before stops by its pidfile")
        let everything = [script, CloudflareExtension.loginPollScript, CloudflareExtension.cancelLoginScript,
                          CloudflareExtension.signOutScript(ExtensionCatalog.cloudflared),
                          CloudflareQuickTunnels.stopAllScript(), CloudflareQuickTunnels.stopSlotScript("ab"),
                          CloudflareQuickTunnels.stopOrphanScript("ab.pid")]
        expect(!everything.contains { $0.contains("pkill") || $0.contains("killall") },
               "cloudflare scripts: nothing is killed by name")
        if let removal = script.range(of: "\(CloudflareExtension.loginHome)'/.cloudflared/cert.pem"),
           let start = script.range(of: "setsid") {
            expect(removal.lowerBound < start.lowerBound, "login script: the old cert.pem goes before cloudflared starts")
        } else {
            expect(false, "login script: deletes the old cert.pem")
        }
        let signOut = CloudflareExtension.signOutScript(ExtensionCatalog.cloudflared)
        expect(signOut.contains("rm -f '\(CloudflareExtension.tokenFile)'") && signOut.contains(CloudflareExtension.certFile)
               && signOut.contains(CloudflareQuickTunnels.stopAllScript()),
               "sign out: token, cert.pem and quick processes all go")
    }

    private static func cloudflareRouteAndPermissions() {
        let body = CloudflareAPIClient.routeBody("web.acme.com")
        let json = (try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys))
            .flatMap { String(data: $0, encoding: .utf8) }
        expectEqual(json, #"{"overwrite_existing":false,"type":"dns","user_hostname":"web.acme.com"}"#,
                    "dns route: cloudflared's request, never overwriting a record")
        func error(_ text: String, status: Int) -> CloudflareAPIClient.APIError? {
            do { _ = try CloudflareAPIClient.parseEnvelope(Data(text.utf8), status: status) } catch {
                return error as? CloudflareAPIClient.APIError
            }
            return nil
        }
        expect(error(#"{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}"#, status: 403)?
                .isPermissionDenied == true, "api: 403 is a refused permission")
        expect(error(#"{"success":false,"errors":[{"code":9109,"message":"Unauthorized"}]}"#, status: 400)?
                .isPermissionDenied == true, "api: code 9109 is a refused permission")
        expectEqual(error(#"{"success":false,"errors":[{"code":81053,"message":"exists"}]}"#, status: 400)?
                        .isPermissionDenied, false, "api: a taken name is not a permission problem")
        expectEqual(CloudflareRoutePlan.recordsLeft(before: ["old.acme.com", "web.acme.com"],
                                                    notDeleted: ["api.acme.com"], wanted: ["web.acme.com"]),
                    ["api.acme.com", "old.acme.com"], "records left: kept until served again")
        // A name whose route failed is a record of the user's own: never
        // DockZ's, so never listed for deletion, even when listing is refused.
        let ingress: [CloudflareRoutePlan.IngressRule] = [
            .init(hostname: "api.acme.com", service: "http://172.17.0.3:80", noTLSVerify: false),
            .init(hostname: "web.acme.com", service: "http://172.17.0.2:80", noTLSVerify: false),
        ]
        let routed = CloudflareRoutePlan.routed(ingress, errors: ["web.acme.com": "already has a DNS record of yours"])
        expectEqual(routed, ["api.acme.com"], "routed: only names whose route worked")
        expectEqual(CloudflareRoutePlan.unusedRouted(routed, wanted: []), ["api.acme.com"],
                    "records left when listing is refused: DockZ's own unused names, not the user's")
        expectEqual(CloudflareExtension.Account.routedHostnames(["routed": "a.acme.com,b.acme.com"]),
                    ["a.acme.com", "b.acme.com"], "routed hostnames read back")
        expectEqual(CloudflareExtension.Account(settings: ["zone": "a", "zoneID": "b", "accountID": "c", "tunnelID": "d"]),
                    nil, "account: settings from before the sign-in modes count as signed out")
    }

    private static func cloudflareQuickPlan() {
        expectEqual(CloudflareQuickTunnels.name(key: "container:web", port: 80), "1a59e7fbd1e3cc6f",
                    "quick name: the same in every app launch")
        let odd = CloudflareQuickTunnels.name(key: "compose:My Proj/wéb'; reboot", port: 443)
        expect(odd.count == 16 && odd.allSatisfy { "0123456789abcdef".contains($0) }, "quick name: hex only, whatever the key")
        expect(CloudflareQuickTunnels.name(key: "container:web", port: 443) != "1a59e7fbd1e3cc6f",
               "quick name: one per port")

        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80, 443])
        let plan = CloudflareRoutePlan.make(targets: [target(web, ports: [80, 443])], containers: [web], previous: [:],
                                            schemes: [web.id: [80: .http, 443: .https]], zone: "")
        let wanted = CloudflareQuickTunnels.wanted(plan.served)
        expectEqual(wanted.map(\.service), ["http://172.17.0.2:80", "https://172.17.0.2:443"],
                    "quick plan: one process per served port, the scheme probed")
        expect(!CloudflareQuickTunnels.isSafe(.init(key: "k", port: 1, service: "http://1.2.3.4;reboot:80"))
               && !CloudflareQuickTunnels.isSafe(.init(key: "k", port: 1, service: "file:///etc/passwd")),
               "quick plan: only http(s)://<IPv4>:<port> reaches a shell line")

        let log = """
        2026-12-21T10:00:00Z INF Requesting new quick Tunnel on https://api.trycloudflare.com...
        2026-12-21T10:00:02Z INF |  https://quiet-river-sample-words.trycloudflare.com                    |
        """
        expectEqual(CloudflareQuickTunnels.url(in: log), "https://quiet-river-sample-words.trycloudflare.com",
                    "quick url: the address, not the API cloudflared asked")
        expectEqual(CloudflareQuickTunnels.url(in: "https://api.trycloudflare.com\nhttps://a.b.trycloudflare.com\n"), nil,
                    "quick url: nothing else counts")

        // An address is shown only once public DNS has it.
        let good = "https://quiet-river-sample-words.trycloudflare.com"
        let script = CloudflareQuickTunnels.checkScript([good, "https://x.trycloudflare.com;reboot", "https://evil.com"])
        expect(script.contains("nslookup 'quiet-river-sample-words.trycloudflare.com' kevin.ns.cloudflare.com")
               && script.contains("marjory.ns.cloudflare.com") && !script.contains("reboot") && !script.contains("evil.com"),
               "quick check: the zone's own servers, and only trycloudflare addresses reach the shell")
        expect(!script.contains("wget") && !script.contains("192.168.64.1") && !script.contains("1.1.1.1")
               && !script.contains("8.8.8.8"),
               "quick check: never a caching resolver (the Mac's, or a public one)")
        expectEqual(CloudflareQuickTunnels.parseCheck("DOCKZ-CF-QUICK-OK \(good)\nDOCKZ-CF-QUICK-OK https://evil.com\n"),
                    [good], "quick check: read, other addresses ignored")
        let urls = ["container:web": [80: good, 443: "https://other-words.trycloudflare.com"]]
        expectEqual(CloudflareQuickTunnels.shown(urls, resolved: []), [:], "quick check: nothing shown before it resolves")
        expectEqual(CloudflareQuickTunnels.shown(urls, resolved: [good]), ["container:web": [80: good]],
                    "quick check: each address shown once it resolves")
    }
}
