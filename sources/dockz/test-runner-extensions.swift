import Foundation

/// Extensions: release metadata from publishers, checksums, the guest
/// protocol, which containers join, and what the Mac remembers.
extension TestRunner {
    static func extensions() {
        extensionReleases()
        extensionChecksums()
        extensionGuestProtocol()
        extensionJoins()
        extensionConfig()
    }

    // MARK: - Publisher metadata

    private static func extensionReleases() {
        let index = Data("""
        {"TarballsVersion":"1.106.6","Tarballs":{"amd64":"tailscale_1.106.6_amd64.tgz","arm64":"tailscale_1.106.6_arm64.tgz"}}
        """.utf8)
        let parsed = try? ExtensionCatalog.parseTailscaleIndex(index)
        expectEqual(parsed?.version, "1.106.6", "tailscale index: version read")
        expectEqual(parsed?.tarball, "tailscale_1.106.6_arm64.tgz", "tailscale index: arm64 tarball picked")
        for (bad, label) in [
            (#"{"TarballsVersion":"1.0","Tarballs":{"arm64":"../evil.tgz"}}"#, "path in tarball name refused"),
            (#"{"TarballsVersion":"../1","Tarballs":{"arm64":"t.tgz"}}"#, "path in version refused"),
            (#"{"TarballsVersion":"1.0","Tarballs":{"amd64":"t.tgz"}}"#, "no arm64 build refused"),
            ("not json", "garbage refused"),
        ] {
            expect((try? ExtensionCatalog.parseTailscaleIndex(Data(bad.utf8))) == nil, "tailscale index: \(label)")
        }

        let digest = String(repeating: "ab", count: 32)
        func release(tag: String = "2026.12.2", asset: String = ExtensionCatalog.cloudflaredAsset,
                     url: String = "https://github.com/cloudflare/cloudflared/releases/download/2026.12.2/x",
                     digest: String? = "sha256:" + String(repeating: "ab", count: 32)) -> Data {
            var entry: [String: Any] = ["name": asset, "browser_download_url": url, "size": 38129246]
            if let digest { entry["digest"] = digest }
            return try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "assets": [entry]])
        }
        let parse = { (data: Data) in
            try ExtensionCatalog.parseGitHubRelease(data, asset: ExtensionCatalog.cloudflaredAsset, publisher: "Cloudflare")
        }
        let good = try? parse(release())
        expectEqual(good?.version, "2026.12.2", "github release: version from tag")
        expectEqual(good?.sha256, digest, "github release: publisher digest used")
        expectEqual(good?.format, .binary, "github release: single binary")
        expectEqual((try? parse(release(tag: "v1.2.3")))?.version, "1.2.3", "github release: v prefix dropped")
        do {
            _ = try parse(release(digest: nil))
            expect(false, "github release: no digest refused")
        } catch {
            expectEqual(error as? ExtensionCatalogError, .noChecksum("Cloudflare"), "github release: no digest refused")
        }
        expect((try? parse(release(digest: "md5:abc"))) == nil, "github release: non-sha256 digest refused")
        expect((try? parse(release(asset: "cloudflared-linux-amd64"))) == nil, "github release: wrong asset refused")
        expect((try? parse(release(url: "http://example.com/x"))) == nil, "github release: plain http refused")

        for version in ["1.106.6", "2026.12.2", "1.0-rc_1"] {
            expect(ExtensionCatalog.isInstallableVersion(version), "version \(version) installable")
        }
        for version in ["", ".hidden", "..", "../1", "1/2", "a b", "1;rm", "é"] {
            expect(!ExtensionCatalog.isInstallableVersion(version), "version \"\(version)\" refused")
        }
        expect(ExtensionCatalog.all.allSatisfy { definition in
            definition.id.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
                && definition.programs.allSatisfy { !$0.isEmpty && !$0.contains("/") && !$0.contains(",") }
        }, "catalog: ids and program names fit the guest receiver's character set")
    }

    // MARK: - Checksums

    private static func extensionChecksums() {
        let hex = "76acc25127c51ea02241030e996e986144d8b9e1097140bba84bd37853ed0c28"
        expectEqual(ExtensionCatalog.parseChecksumFile(Data(hex.utf8)), hex, "checksum file: bare digest")
        expectEqual(ExtensionCatalog.parseChecksumFile(Data("\(hex.uppercased())  tailscale.tgz\n".utf8)), hex,
                    "checksum file: digest followed by a name, any case")
        expect(ExtensionCatalog.parseChecksumFile(Data("<html>not found</html>".utf8)) == nil,
               "checksum file: an error page is not a digest")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-verify-\(getpid())")
        try? Data("hello\n".utf8).write(to: file)
        // `printf 'hello\n' | shasum -a 256`
        let helloDigest = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
        expectEqual(try? VerifiedDownload.sha256(of: file), helloDigest, "sha256 of a file")
        expect((try? VerifiedDownload.verify(file, sha256: helloDigest.uppercased(), named: "x")) != nil,
               "verify: matching digest kept")
        expect(FileManager.default.fileExists(atPath: file.path), "verify: matching file kept on disk")
        do {
            try VerifiedDownload.verify(file, sha256: String(repeating: "0", count: 64), named: "x")
            expect(false, "verify: wrong digest refused")
        } catch {
            expectEqual(error as? VerifiedDownload.Failure, .digestMismatch("x"), "verify: wrong digest refused")
        }
        expect(!FileManager.default.fileExists(atPath: file.path), "verify: wrong file deleted, never kept")
    }

    // MARK: - Guest protocol

    private static func extensionGuestProtocol() {
        let release = ExtensionRelease(version: "1.106.6", url: URL(string: "https://x/t.tgz")!,
                                       sha256: String(repeating: "a", count: 64), format: .tgz)
        expectEqual(ExtensionGuestTransfer.header(extensionID: "tailscale", release: release, size: 42,
                                                  programs: ["tailscale", "tailscaled"]),
                    "tailscale 1.106.6 \(String(repeating: "a", count: 64)) 42 tgz tailscale,tailscaled\n",
                    "transfer: header matches dockz-ext-receive's fields")
        expectEqual(ExtensionGuestTransfer.parseAnswer("DOCKZ-EXT-OK 1.106.6 61234\n"),
                    .success(.init(version: "1.106.6", kilobytes: 61234)), "transfer: OK answer")
        expectEqual(ExtensionGuestTransfer.parseAnswer("DOCKZ-EXT-ERR checksum mismatch after transfer\n"),
                    .failure(.rejected("checksum mismatch after transfer")), "transfer: refusal reason kept")
        expectEqual(ExtensionGuestTransfer.parseAnswer(""), .failure(.noAnswer), "transfer: silence is a failure")
        let now = Date()
        expect(ExtensionGuestTransfer.deadline(forBytes: 40_000_000, from: now).timeIntervalSince(now) > 60,
               "transfer: deadline grows with size, not the shell's 30 s")

        let status = ExtensionGuestScripts.parseStatus("""
        noise
        DOCKZ-EXT-STATUS tailscale 1.106.6 61234 running 1.106.5
        DOCKZ-EXT-STATUS cloudflared - 0 none -
        DOCKZ-EXT-STATUS broken x y z
        """)
        expectEqual(status["tailscale"], .init(version: "1.106.6", kilobytes: 61234, service: .running, previous: "1.106.5"),
                    "status: installed and running")
        expectEqual(status["cloudflared"], .init(version: nil, kilobytes: 0, service: .none), "status: not installed")
        expect(status["broken"] == nil, "status: malformed line ignored")

        expectEqual(ExtensionGuestScripts.quoted("it's"), "'it'\\''s'", "shell quoting: single quote escaped")
        let activate = ExtensionGuestScripts.activate(ExtensionCatalog.tailscale, version: "1.106.6")
        expect(activate.contains("rc-service dockz-ext.tailscale restart </dev/null >/dev/null 2>&1"),
               "activate: service started with stdio off the session socket")
        let waiting = ExtensionGuestScripts.activate(ExtensionCatalog.cloudflared, version: "1")
        expect(!waiting.contains("rc-update add"), "activate: a service that waits for setup joins no boot runlevel")
        expect(waiting.contains("else s=waiting; fi"), "activate: without its required file it is not started")
        expectEqual(ExtensionGuestScripts.parseActivated("DOCKZ-EXT-ACTIVE running\n"), "running", "activate: result read")
        let remove = ExtensionGuestScripts.remove("tailscale")
        expect(remove.contains("rm -rf '/var/lib/dockz/extensions/tailscale' /var/log/dockz-ext.tailscale.log"),
               "remove: programs, state and log deleted")
        expect(remove.contains("rc-update del dockz-ext.tailscale default"), "remove: service unregistered")
        expect(ExtensionGuestScripts.parseRemoved("x\nDOCKZ-EXT-REMOVED\n"), "remove: result read")
        expect(!ExtensionGuestScripts.parseRemoved(""), "remove: silence is not success")
        let conf = ExtensionGuestScripts.serviceConf(ExtensionCatalog.tailscale.service!)
        expect(conf.contains("EXT_COMMAND='tailscaled'") && conf.contains("--state=/var/lib/dockz/extensions/tailscale/state/"),
               "service.conf: command and arguments written")
        expect(!conf.contains(";"), "service.conf: no extra shell commands")
    }

    // MARK: - Joins

    private static func extensionJoins() {
        func container(_ name: String, running: Bool = true, project: String? = nil, service: String? = nil,
                       labels extra: [String: String] = [:]) -> ContainerSummary {
            var labels = extra
            if let project { labels["com.docker.compose.project"] = project }
            if let service { labels["com.docker.compose.service"] = service }
            return ContainerSummary(dict: [
                "Id": name + "-id", "Names": ["/" + name], "Image": "x", "ImageID": "sha256:x",
                "State": running ? "running" : "exited", "Status": "", "Labels": labels, "Created": 0,
            ])!
        }
        let api = container("shop-api-1", project: "shop", service: "api")
        let recreated = container("shop-api-2", project: "shop", service: "api")
        let solo = container("redis")
        let labelled = container("web", labels: ["dockz.tailscale": "JOIN"])
        let stopped = container("old", running: false, labels: ["dockz.tailscale": "join"])

        expectEqual(ExtensionJoinModel.key(for: api), "compose:shop/api", "join key: compose project and service")
        expectEqual(ExtensionJoinModel.key(for: recreated), ExtensionJoinModel.key(for: api),
                    "join key: survives a compose recreate with a new name")
        expectEqual(ExtensionJoinModel.key(for: solo), "container:redis", "join key: plain container by name")

        let images: ExtensionJoinModel.ImageLabels = ["sha256:x": [:]]
        let selections: [String: ExtensionJoinModel.Selection] = ["compose:shop/api": .init(ports: [9090, 8080])]
        let targets = ExtensionJoinModel.targets(extensionID: "tailscale",
                                                 containers: [api, solo, labelled, stopped], selections: selections, images: images)
        expectEqual(targets.map(\.key), ["compose:shop/api", "container:web"],
                    "joins: chosen or labelled running containers only, nothing by default")
        expectEqual(targets.first?.ports, [8080, 9090], "joins: chosen ports kept, sorted")
        expectEqual(targets.last?.ports, nil, "joins: a label means every declared port")
        expect(ExtensionJoinModel.targets(extensionID: "cloudflared", containers: [labelled], selections: [:], images: images).isEmpty,
               "joins: a label for one extension does not join another")

        let moved = ExtensionJoinModel.targets(extensionID: "tailscale", containers: [recreated, labelled],
                                               selections: ["compose:shop/api": .init(ports: [8080])], images: images)
        let diff = ExtensionJoinModel.difference(applied: targets, wanted: moved)
        expectEqual(diff.add.map(\.containerID), ["shop-api-2-id"], "joins diff: recreated container added")
        expectEqual(diff.remove.map(\.containerID), ["shop-api-1-id"], "joins diff: old container removed")
        let same = ExtensionJoinModel.difference(applied: targets, wanted: targets)
        expect(same.add.isEmpty && same.remove.isEmpty, "joins diff: nothing to do when nothing changed")
    }

    // MARK: - What the Mac remembers

    private static func extensionConfig() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-extensions-\(getpid()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        expectEqual(ExtensionsConfig.load(from: url), ExtensionsConfig(), "extensions.json: missing file is empty")

        var config = ExtensionsConfig()
        config.installed["tailscale"] = .init(version: "1.106.6", installedAt: Date(timeIntervalSince1970: 1_766_000_000))
        config.joins["tailscale"] = ["compose:shop/api": .init(ports: [8080])]
        try? config.save(to: url)
        expectEqual(ExtensionsConfig.load(from: url), config, "extensions.json: round trip")
        try? Data(#"{"installed":{}}"#.utf8).write(to: url)
        expectEqual(ExtensionsConfig.load(from: url), ExtensionsConfig(), "extensions.json: older file without joins")
        try? Data("garbage".utf8).write(to: url)
        expectEqual(ExtensionsConfig.load(from: url), ExtensionsConfig(), "extensions.json: unreadable file is empty")
        config.forget("tailscale")
        expect(config.installed.isEmpty && config.joins.isEmpty, "remove: installed version and joins forgotten")

        let running = ExtensionGuestScripts.Status(version: "1.106.6", kilobytes: 1, service: .running)
        let remembered = ExtensionsConfig.Installed(version: "1.100.0", installedAt: Date())
        expectEqual(ExtensionStore.phase(status: running, remembered: nil), .installed(running), "phase: VM has it")
        expectEqual(ExtensionStore.phase(status: .init(version: nil, kilobytes: 0, service: .none), remembered: remembered),
                    .missing(version: "1.100.0"), "phase: remembered but gone from the VM")
        expectEqual(ExtensionStore.phase(status: nil, remembered: nil), .notInstalled, "phase: never installed")

        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-ext-cache-\(getpid())")
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        for name in ["tailscale-1.106.6", "tailscale-1.100.0", "cloudflared-2026.12.2", "tailscalex-1"] {
            FileManager.default.createFile(atPath: cache.appendingPathComponent(name).path, contents: Data())
        }
        ExtensionStore.deleteCachedDownloads(of: "tailscale", in: cache)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: cache.path))?.sorted() ?? []
        expectEqual(left, ["cloudflared-2026.12.2", "tailscalex-1"], "cache: only that extension's downloads deleted")
    }
}
