import Foundation

/// Updates decided on the Mac: which version is newer, when the user is
/// told, what a health answer means, what the menu bar counts, and whose
/// label may join a container. The guest side runs under /bin/sh in
/// test-runner-extension-version-scripts.swift.
extension TestRunner {
    static func extensionUpdates() {
        versionOrder()
        updateDecisions()
        healthVerdicts()
        labelsFromImages()
        MainActor.assumeIsolated {
            updatesInStore()
            menuSummary()
        }
    }

    private static func versionOrder() {
        for (new, old) in [("1.106.10", "1.106.9"), ("2026.12.2", "2026.9.30"), ("2.0", "1.99.99"),
                           ("1.2.1", "1.2"), ("1.0", "1.0-rc1"), ("1.0-rc10", "1.0-rc9")] {
            expect(UpdateRecord.isNewer(new, than: old), "version order: \(new) after \(old)")
            expect(!UpdateRecord.isNewer(old, than: new), "version order: \(old) not after \(new)")
        }
        for (a, b) in [("1.2", "1.2.0"), ("1.2.3", "1.2.3"), ("nightly", "1.0"), ("2.0", "nightly"), ("1..2", "1.0")] {
            expect(!UpdateRecord.isNewer(a, than: b), "version order: \(a) is not newer than \(b)")
        }
        let now = Date()
        func due(_ hours: Double, answered: Bool) -> Bool {
            UpdateChecker.isDue(.init(at: now.addingTimeInterval(-hours * 3600), answered: answered), now: now)
        }
        expect(UpdateChecker.isDue(nil, now: now), "update check: due when never asked")
        expect(!due(23, answered: true) && due(24, answered: true), "update check: once a day")
        expect(!due(0.5, answered: false) && due(1, answered: false), "update check: a failed one again after an hour")
    }

    private static func updateDecisions() {
        var record = UpdateRecord(latest: "2.0")
        expectEqual(record.decision(installed: "1.0", autoUpdate: false),
                    .init(available: "2.0", notify: true, install: false), "update: new version told, not installed")
        expectEqual(record.decision(installed: "1.0", autoUpdate: true),
                    .init(available: "2.0", notify: false, install: true), "update: installed by itself when asked to")
        record.notified = "2.0"
        expect(!record.decision(installed: "1.0", autoUpdate: false).notify, "update: told once per version")
        record.failed = "2.0"
        let failed = record.decision(installed: "1.0", autoUpdate: true)
        expect(failed.available == "2.0" && !failed.install && !failed.notify,
               "update: a version that failed here is offered, never installed by itself again")
        record.latest = "2.1"
        expect(record.decision(installed: "1.0", autoUpdate: true).install && record.decision(installed: "1.0", autoUpdate: false).notify,
               "update: the version after a failed one counts as new")
        expectEqual(record.decision(installed: "2.1", autoUpdate: true), .init(), "update: nothing when up to date")
        expectEqual(record.decision(installed: "3.0", autoUpdate: true), .init(), "update: never back to an older version")
    }

    private static func healthVerdicts() {
        func health(_ service: ExtensionGuestScripts.Status.Service, answers: Bool = true, connected: Bool = false,
                    identity: String? = nil, runs: Bool = true) -> ExtensionHealth {
            .init(version: "1", programsRun: runs, service: service,
                  reading: .init(answers: answers, connected: connected, identity: identity))
        }
        let connected = health(.running, connected: true, identity: "node 100.64.0.8")
        let offline = health(.running)
        let unset = health(.waiting, answers: false)
        let cases: [(ExtensionHealth, ExtensionHealth?, Bool, String)] = [
            (connected, connected, true, "same node, connected"),
            (offline, connected, false, "was connected, is not"),
            (health(.running, connected: true, identity: "node-1 100.64.0.9"), connected, false, "another node"),
            (offline, offline, true, "was not connected before either"),
            (health(.running, answers: false), offline, false, "daemon stopped answering"),
            (health(.stopped, answers: false), offline, false, "service died"),
            (health(.stopped, answers: false), health(.stopped, answers: false), true, "was already down"),
            (unset, unset, true, "not set up, only its programs count"),
            (health(.waiting, answers: false, runs: false), unset, false, "not set up and programs do not run"),
            (unset, connected, false, "lost its set-up"),
            (offline, nil, true, "first install, up"),
            (health(.running, answers: false), nil, false, "first install, restarting over and over"),
            (unset, nil, true, "first install, waits for the user"),
        ]
        for (after, before, fine, label) in cases {
            expectEqual(after.problem(comparedTo: before) == nil, fine, "health: \(label)")
        }

        var answers: [ExtensionHealth?] = [nil, offline, connected]
        expectEqual(ExtensionHealth.wait(comparedTo: connected, patience: 5, interval: 0) { answers.removeFirst() },
                    .healthy, "health: waits while it comes up")
        expectEqual(ExtensionHealth.wait(comparedTo: connected, patience: 0, interval: 0) { offline },
                    .unhealthy("it did not reconnect"), "health: says why when time is up")
        expectEqual(ExtensionHealth.wait(comparedTo: connected, patience: 0, interval: 0) { nil },
                    .unknown, "health: silence is not a verdict")

        let running = #"{"BackendState":"Running","Self":{"DNSName":"dockz.ts.net.","TailscaleIPs":["100.64.0.8"]}}"#
        let marker = TailscaleExtension.statusMarker
        let node = TailscaleExtension.health.parse("\(marker)-BEGIN\n\(running)\n\(marker)-END")
        expect(node.answers && node.connected && node.identity == "dockz.ts.net 100.64.0.8", "health: tailscale node read")
        expectEqual(TailscaleExtension.health.parse("\(marker)-BEGIN\n\n\(marker)-END"), .init(), "health: tailscaled down")
        let alive = CloudflareExtension.aliveMarker, ready = CloudflareExtension.readyMarker
        expectEqual(CloudflareExtension.health.parse("\(alive)\n\(ready) 4"), .init(answers: true, connected: true),
                    "health: cloudflared connected")
        expectEqual(CloudflareExtension.health.parse("\(alive)\n\(ready) -"), .init(answers: true, connected: false),
                    "health: cloudflared alive without a connection")
        expectEqual(CloudflareExtension.health.parse("\(ready) -"), .init(), "health: cloudflared down")
    }

    private static func labelsFromImages() {
        for definition in ExtensionCatalog.all {
            let label = definition.label
            expectEqual(ExtensionJoinModel.label(for: definition.id), label, "label \(label): the one the catalog declares")
            func container(_ value: String) -> ContainerSummary {
                ContainerSummary(dict: ["Id": "c", "Names": ["/web"], "Image": "x", "ImageID": "sha256:i",
                                        "State": "running", "Labels": [label: value]])!
            }
            func joins(_ value: String, _ images: ExtensionJoinModel.ImageLabels) -> Bool {
                let all = [container(value)]
                let target = !ExtensionJoinModel.targets(extensionID: definition.id, containers: all, selections: [:], images: images).isEmpty
                let key = !ExtensionJoinModel.joinedKeys(extensionID: definition.id, containers: all, selections: [:], images: images).isEmpty
                expectEqual(target, key, "label \(label): both readings of a label agree")
                return target
            }
            expect(joins("join", ["sha256:i": [:]]), "label \(label): written by whoever ran the container")
            expect(!joins("join", ["sha256:i": [label: "join"]]), "label \(label): one that comes with the image joins nothing")
            expect(!joins("join", [:]), "label \(label): nothing before the image is known")
            expect(joins("join", ["sha256:i": [label: "off"]]), "label \(label): set over the image's own value")
            expect(!joins("no", ["sha256:i": [:]]), "label \(label): other values join nothing")
            expectEqual(ExtensionJoinModel.unknownImages(containers: [container("join")], extensionIDs: [definition.id], images: [:]),
                        ["sha256:i"], "label \(label): its image is looked up")
            expect(ExtensionJoinModel.unknownImages(containers: [container("join")], extensionIDs: [definition.id],
                                                    images: ["sha256:i": [:]]).isEmpty, "label \(label): once")
        }
        expectEqual(ExtensionCatalog.all.map(\.label), ["dockz.tailscale", "dockz.cloudflare"], "labels: as documented")

        let engine = FakeDockerEngine(["/images/sha256:i/json": #"{"Config":{"Labels":{"a":"b"}}}"#,
                                       "/images/sha256:n/json": #"{"Config":{"Labels":null}}"#])
        let api = DockerAPIClient(endpoint: .unixSocket(path: engine.path))
        func ask(_ id: String) -> DockerAPIClient.ImageLabelsAnswer? {
            let done = DispatchSemaphore(value: 0)
            var answer: DockerAPIClient.ImageLabelsAnswer?
            api.imageLabels(id: id) { answer = $0; done.signal() }
            _ = done.wait(timeout: .now() + 5)
            return answer
        }
        expectEqual(ask("sha256:i"), .labels(["a": "b"]), "image labels: read")
        expectEqual(ask("sha256:n"), .labels([:]), "image labels: none")
        engine.stop()
        expectEqual(ask("sha256:i"), .noAnswer, "image labels: a silent engine is not an image without labels")
    }

    @MainActor private static func updatesInStore() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-ext-updates-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DockzPaths(baseDirectory: root)
        let store = ExtensionStore(paths: paths)
        var told: [String] = []
        store.notify = { title, _ in told.append(title) }
        let id = TailscaleExtension.id
        store.updateFound(id, latest: "2.0")
        expect(store.config.updates.isEmpty && told.isEmpty, "updates: nothing about an extension that is not installed")

        store.config.installed[id] = .init(version: "1.0", installedAt: Date(timeIntervalSince1970: 0))
        store.config.joins[id] = ["container:web": .init(ports: [80])]
        store.config.settings[id] = ["loginServer": "https://hs.example.com"]
        store.config.nodePorts[id] = ["container:web": ["80": 18080]]
        let setup = store.config
        store.updateFound(id, latest: "2.0")
        store.updateFound(id, latest: "2.0")
        expectEqual(told, ["Tailscale 2.0 is available"], "updates: one notification per version")
        expectEqual(store.availableUpdate(id), "2.0", "updates: offered")
        expectEqual(ExtensionStore(paths: paths).config.updates[id]?.notified, "2.0", "updates: told is remembered across launches")

        let status = ExtensionGuestScripts.Status(version: "2.0", kilobytes: 1, service: .running, previous: "1.0")
        store.followVersions([id: status], now: Date(timeIntervalSince1970: 1_766_000_000))
        expectEqual(store.config.installed[id]?.version, "2.0", "updates: the version the VM runs is the one remembered")
        expect(store.availableUpdate(id) == nil, "updates: nothing to offer after it")
        expect(store.config.joins == setup.joins && store.config.settings == setup.settings
               && store.config.nodePorts == setup.nodePorts, "updates: joins, sign-in server and ports are untouched")

        store.updateFailed(ExtensionCatalog.tailscale, version: "3.0", why: "it does not answer", kept: "2.0")
        store.updateFound(id, latest: "3.0")
        expect(told.last == "Tailscale was not updated" && told.count == 2, "updates: a failed one is told once")
        expect(store.notices[id]?.contains("Version 2.0 runs again") == true, "updates: and explained on the card")

        store.engineChanged(available: true)
        store.phases[id] = .installed(status)
        store.config.autoUpdate = true
        store.cloudflare.signingIn = true
        expect(store.isBusy(CloudflareExtension.id) && !store.isBusy(id), "updates: wait for a sign-in under way")
        store.actOnUpdate(id)
        expectEqual(store.phase(id), .installed(status), "updates: automatic never repeats a failed version")

        // The pass that shares containers asks each extension for its status,
        // which may restart it: not while its programs change. While a new
        // version only downloads the passes go on, or a container the user
        // stops sharing would stay reachable until the download is done.
        var asked = 0
        store.apiProvider = { asked += 1; return nil }
        store.shellProvider = { { _, done in done(.failure(CancellationError())) } }
        store.phases[id] = .working("Downloading…")
        store.syncJoins()
        expectEqual(asked, 1, "updates: joins go on while a new version downloads")
        let before = store.changes
        store.beginChange(id)
        store.syncJoins()
        expectEqual(asked, 1, "updates: joins wait while its programs change")
        store.endChange(id)
        store.syncJoins()
        expectEqual(asked, 2, "updates: joins go on after it")

        // Answers asked for before the change, and no answer at all.
        let old = "\(ExtensionGuestScripts.statusMarker) \(id) 1.0 5 running -"
        store.phases[id] = .installed(status)
        expect(store.applyStatuses(old, since: before).isEmpty, "updates: an answer from before the change is dropped")
        store.applyStatuses("", since: store.changes)
        expectEqual(store.phase(id), .installed(status), "status: an extension not asked about is not gone")

        // What went wrong outlives the next status.
        let cloudflare = CloudflareExtension.id
        store.notices[cloudflare] = "Not installed: x"
        store.applyStatuses("\(ExtensionGuestScripts.statusMarker) \(cloudflare) - 0 none -", since: store.changes)
        expect(store.phase(cloudflare) == .notInstalled && store.notices[cloudflare] == "Not installed: x",
               "status: the next one does not erase why an install failed")

        store.saveConfig()
        expectEqual(ExtensionsConfig.load(from: paths.extensionsConfig), store.config, "extensions.json: updates and the setting kept")
        store.config.forget(id)
        expect(store.config.updates[id] == nil && store.config.autoUpdate, "remove: its updates forgotten, the setting stays")
    }

    @MainActor private static func menuSummary() {
        expect(ExtensionMenuSummary().sharedTitle == nil, "menu: no line when nothing is shared")
        expectEqual(ExtensionMenuSummary(inTailnet: 3, isPublic: 1).sharedTitle, "Shared: 3 in tailnet, 1 public", "menu: both")
        expectEqual(ExtensionMenuSummary(isPublic: 2).sharedTitle, "Shared: 2 public", "menu: only what there is")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-ext-menu-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExtensionStore(paths: DockzPaths(baseDirectory: root))
        store.engineChanged(available: true)
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80]), api = joinedContainer("api", ip: "172.17.0.3", ports: [81])
        store.localContainers = [web, api]
        let tailscale = TailscaleExtension.id, cloudflare = CloudflareExtension.id
        for container in [web, api] {
            let key = ExtensionJoinModel.key(for: container)
            store.config.joins[tailscale, default: [:]][key] = .init(ports: nil)
            store.config.joins[cloudflare, default: [:]][key] = .init(ports: nil)
        }
        store.config.nodePorts[tailscale] = [ExtensionJoinModel.key(for: web): ["80": 80], ExtensionJoinModel.key(for: api): ["81": 81]]
        store.config.settings[cloudflare] = [CloudflareExtension.modeKey: "quick"]
        store.config.installed[tailscale] = .init(version: "1.0", installedAt: Date())
        store.config.installed[cloudflare] = .init(version: "1.0", installedAt: Date())
        store.config.updates[tailscale] = UpdateRecord(latest: "1.1")
        expect(store.menuSummary.sharedTitle == nil, "menu: chosen but not served yet is not shared")
        store.tailscale.update(.init(status: nil, serving: [80: "172.17.0.2:80", 81: "172.17.0.3:81"], fence: []))
        store.cloudflare.quickURLs = [ExtensionJoinModel.key(for: web): [80: "https://a.trycloudflare.com"]]
        expectEqual(store.menuSummary, .init(inTailnet: 2, isPublic: 1, updates: ["Tailscale 1.1"]), "menu: counts what is served")
        store.engineChanged(available: false)
        expect(store.menuSummary.sharedTitle == nil, "menu: nothing shared with the VM down")
    }
}
