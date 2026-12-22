import Foundation

/// One rule for the whole app: what cannot be used shows nothing old and
/// takes no action, and "no answer" is never shown as "nothing there".
extension TestRunner {
    static func engineState() {
        engineStateTable()
        MainActor.assumeIsolated {
            localEngineLifecycle()
            remoteKeepsItsData()
            actionsWithoutEngine()
            extensionsWithoutVM()
        }
    }

    /// Lets main-queue work run until `done`, at most `seconds`.
    @discardableResult
    static func spin(_ seconds: TimeInterval = 5, until done: () -> Bool = { false }) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return done()
    }

    private static func engineStateTable() {
        func make(_ vm: VMState, _ docker: Bool, _ work: String? = nil) -> LocalEngineState {
            .make(vm: vm, dockerReady: docker, maintenance: work)
        }
        for docker in [false, true] {
            // dockerReady is still true while the VM goes down.
            expectEqual(make(.stopped, docker), .off, "engine state: stopped, docker \(docker)")
            expectEqual(make(.starting, docker), .booting, "engine state: starting, docker \(docker)")
            expectEqual(make(.stopping, docker), .stopping, "engine state: stopping, docker \(docker)")
            expectEqual(make(.failed("x"), docker), .failed("x"), "engine state: failed, docker \(docker)")
            expectEqual(make(.stopped, docker, "disk"), .maintenance("disk"), "engine state: disk work, docker \(docker)")
        }
        expectEqual(make(.running, false), .connecting, "engine state: VM up, dockerd not yet")
        expectEqual(make(.running, true), .ready, "engine state: ready")

        let all: [LocalEngineState] = [.off, .booting, .connecting, .ready, .stopping, .failed("x"), .maintenance("disk")]
        expectEqual(all.filter(\.canStart), [.off, .failed("x")], "engine state: Start offered only when it would start")
        expectEqual(all.filter(\.canStop), [.connecting, .ready], "engine state: Stop offered only when it runs")
        for state in all where state != .ready {
            let cover = EngineCover.make(local: state, remoteName: nil, answered: true, problem: nil)
            expect(cover != nil, "engine cover: pages covered while \(state)")
            expectEqual(cover?.action == .startVM, state.canStart, "engine cover: Start VM only when possible (\(state))")
        }
        expect(EngineCover.make(local: .ready, remoteName: nil, answered: true, problem: nil) == nil,
               "engine cover: nothing over a page whose engine answered")
        expect(EngineCover.make(local: .ready, remoteName: nil, answered: false, problem: nil)?.busy == true,
               "engine cover: loading, not empty, before the first answer")
        expectEqual(EngineCover.make(local: nil, remoteName: "prod", answered: false, problem: "refused"),
                    .init(title: "Could not reach prod", hint: "refused", action: .retry),
                    "engine cover: an unreachable remote is not an empty one")
        let covered = DashboardRootView.Section.allCases.filter { DashboardRootView.list(for: $0) != nil }
        expectEqual(covered.map(\.rawValue), ["Monitor", "Containers", "Stacks", "Images", "Volumes", "Networks"],
                    "engine cover: every Docker page")
    }

    private static func fakeEngine(_ name: String) -> FakeDockerEngine {
        FakeDockerEngine([
            "/info": "{\"ServerVersion\":\"29\",\"OperatingSystem\":\"x\",\"NCPU\":2,\"MemTotal\":1024}",
            "/containers/json": "[{\"Id\":\"\(name)\",\"Names\":[\"/\(name)\"],\"Image\":\"x\",\"ImageID\":\"sha256:x\","
                + "\"State\":\"running\",\"Status\":\"\",\"Created\":0,\"Labels\":{},\"Ports\":[]}]",
            "/images/json": "[{\"Id\":\"sha256:i\",\"RepoTags\":[\"x:1\"],\"Size\":1,\"Created\":0}]",
            "/volumes": "{\"Volumes\":[{\"Name\":\"v\",\"Driver\":\"local\",\"Mountpoint\":\"/v\"}]}",
            "/networks": "[{\"Id\":\"n\",\"Name\":\"\(name)-net\",\"Driver\":\"bridge\",\"Scope\":\"local\"}]",
        ])
    }

    @MainActor private static func localEngineLifecycle() {
        let engine = fakeEngine("web")
        defer { engine.stop() }
        let store = DashboardStore()
        let client = DockerAPIClient(endpoint: .unixSocket(path: engine.path))
        store.localAPIProvider = { [unowned store] in store.localEngine.isReady ? client : nil }
        let lists: [DashboardStore.EngineList] = [.containers, .images, .volumes, .networks]
        func load() -> Bool {
            store.refreshAll()
            return spin { lists.allSatisfy { store.engineCover(for: $0) == nil } }
        }

        store.localEngineChanged(to: .ready)
        expect(lists.allSatisfy { store.engineCover(for: $0)?.busy == true }, "engine lifecycle: loading before any answer")
        expect(load(), "engine lifecycle: pages open once the engine answers")
        expectEqual(store.containers.map(\.name), ["web"], "engine lifecycle: containers listed")

        // dockerd restarting: no answer keeps what is shown.
        let paths = ["/containers/json", "/images/json", "/volumes", "/networks"]
        func counts() -> [Int] { [store.containers.count, store.images.count, store.volumes.count, store.networks.count] }
        expectEqual(counts(), [1, 1, 1, 1], "engine lifecycle: every list read")
        paths.forEach { engine.answer($0, with: nil) }
        store.refreshAll()
        spin(0.5)
        expectEqual(counts(), [1, 1, 1, 1], "engine lifecycle: no answer keeps the lists")
        // An engine without volumes answers with null, not an empty list.
        paths.forEach { engine.answer($0, with: $0 == "/volumes" ? "{\"Volumes\":null}" : "[]") }
        store.refreshAll()
        expect(spin { counts() == [0, 0, 0, 0] }, "engine lifecycle: an empty answer empties the lists")

        // Everything read from the VM goes the moment it stops.
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        store.containers = [web]
        store.openDetail(for: web)
        store.detailLogs = "old"
        store.busyIDs = ["web"]
        store.monitor.start(api: { store.localAPIProvider() }, shell: { nil }, containers: { store.containers })
        defer { store.monitor.stop() }
        expect(store.monitor.runningCount == 1 && !store.monitor.engineInfoLabel.isEmpty, "engine lifecycle: monitor measures")
        store.baseSystem = ["KERNEL": "6"]
        store.imageInspect = .init(id: "x", title: "x", json: "{}")
        store.engineConfigText = "{\"a\":1}"
        store.loadedEngineConfig = "{\"a\":1}"
        store.localEngineChanged(to: .stopping)
        expect(store.containers.isEmpty && store.images.isEmpty && store.volumes.isEmpty && store.networks.isEmpty,
               "engine lifecycle: stopping clears every list")
        expect(store.selectedContainer == nil && store.detailLogs.isEmpty && store.imageInspect == nil
               && store.busyIDs.isEmpty && store.engineInfo == nil, "engine lifecycle: stopping closes what was open")
        expect(store.monitor.runningCount == 0 && store.monitor.engineInfoLabel.isEmpty && store.monitor.rows.isEmpty,
               "engine lifecycle: stopping clears the monitor")
        expect(store.baseSystem.isEmpty && store.engineConfigText == "{}" && !store.canApplyEngineConfig,
               "engine lifecycle: stopping clears what Settings read from the VM")
        expect(lists.allSatisfy { store.engineCover(for: $0) != nil }, "engine lifecycle: every page covered")

        // An edit of daemon.json is the user's work, not the VM's data.
        store.localEngineChanged(to: .ready)
        store.loadedEngineConfig = "{}"
        store.engineConfigText = "{\"edited\":1}"
        store.localEngineChanged(to: .off)
        expectEqual(store.engineConfigText, "{\"edited\":1}", "engine lifecycle: an unsaved edit survives")

        // An answer on its way when the VM stops must not bring data back.
        engine.answer("/containers/json", with: "[{\"Id\":\"old\",\"Names\":[\"/old\"],\"Image\":\"x\",\"ImageID\":\"x\","
            + "\"State\":\"running\",\"Status\":\"\",\"Created\":0,\"Labels\":{},\"Ports\":[]}]")
        store.localEngineChanged(to: .ready)
        engine.hold(true)
        store.refreshAll()
        spin(0.3)
        store.localEngineChanged(to: .stopping)
        store.localEngineChanged(to: .off)
        store.localEngineChanged(to: .ready)
        engine.hold(false)
        spin(0.7)
        expect(store.containers.isEmpty && store.engineCover(for: .containers) != nil,
               "engine lifecycle: an answer from before the stop is dropped")
        expect(load() && store.containers.map(\.name) == ["old"], "engine lifecycle: the new session loads")
    }

    @MainActor private static func remoteKeepsItsData() {
        let engine = fakeEngine("remote")
        defer { engine.stop() }
        let store = DashboardStore()
        let remote = DockerEnvironment(name: "prod", kind: .socket, address: engine.path, port: nil)
        store.environments.save(remote)
        defer { store.environments.remove(remote.id) }
        store.localEngineChanged(to: .ready)
        store.switchEnvironment(to: remote.id)
        expect(spin { store.engineCover(for: .containers) == nil }, "remote engine: loads")
        store.baseSystem = ["KERNEL": "6"]
        store.localEngineChanged(to: .off)
        expectEqual(store.containers.map(\.name), ["remote"], "remote engine: stays when the local VM stops")
        expect(store.engineReady && store.engineCover(for: .containers) == nil, "remote engine: usable with the VM off")
        expect(store.baseSystem.isEmpty, "remote engine: the VM's own data goes all the same")
        expect(!store.extensions.vmReachable, "remote engine: extensions follow the VM, not the shown engine")

        // One request refused while the rest works: that page says so.
        engine.answer("/volumes", with: nil)
        store.switchEnvironment(to: nil)
        store.switchEnvironment(to: remote.id)
        expect(spin { store.engineCover(for: .volumes)?.action == .retry && store.engineCover(for: .images) == nil },
               "remote engine: a list it refuses is reported on its page, not loading forever")
        engine.answer("/volumes", with: "{\"Volumes\":null}")
        store.retryEngine()
        expect(store.engineCover(for: .volumes)?.busy == true, "remote engine: Try Again shows that it asks")
        expect(spin { store.engineCover(for: .volumes) == nil }, "remote engine: the page opens once it answers")

        store.switchEnvironment(to: nil)
        expect(store.containers.isEmpty && store.engineCover(for: .containers)?.action == .startVM,
               "remote engine: back to a stopped local VM shows the VM's state")
    }

    @MainActor private static func actionsWithoutEngine() {
        let store = DashboardStore()
        store.localEngineChanged(to: .ready)
        store.localEngineChanged(to: .off)
        let web = joinedContainer("web", ip: nil, ports: [])
        var form = RunContainerForm()
        form.image = "nginx"
        let actions: [(String, () -> Void)] = [
            ("start container", { store.containerAction("start", web) }),
            ("remove container", { store.removeContainer(web) }),
            ("prune images", { store.pruneImages() }),
            ("prune volumes", { store.pruneVolumes() }),
            ("run container", { store.runContainer(form) { expect(!$0, "engine off: run container reports failure") } }),
            ("pull image", { store.pullImage(reference: "nginx") }),
            ("terminal", { store.openContainerTerminal(web) }),
            ("duplicate", { store.beginDuplicateContainer(web) }),
            ("edit", { store.beginEditContainer(web) }),
            ("create network", { store.createNetwork(name: "n") }),
            ("stack up", { store.stackUp(name: "s", composePath: "/nonexistent") }),
            ("stack down", { store.stackDown(name: "s") }),
            ("deploy stack", { store.deployStackFromEditor(name: "s", yaml: "x", existingPath: nil) }),
            ("share container", { store.extensions.setJoined(true, container: web, extensionID: TailscaleExtension.id) }),
            ("install extension", { store.extensions.install(TailscaleExtension.id) }),
            ("remove extension", { store.extensions.remove(TailscaleExtension.id) }),
            ("tailscale sign-in", { store.extensions.tailscale.signIn() }),
            ("tailscale sign-out", { store.extensions.tailscale.signOut() }),
            ("cloudflare sign-in", { store.extensions.signInToCloudflare() }),
            ("quick tunnels", { store.extensions.useQuickTunnels() }),
        ]
        for (name, action) in actions {
            store.lastError = nil
            action()
            expectEqual(store.lastError, LocalEngineState.off.unavailableMessage, "engine off: \(name) says why it cannot run")
        }
        expect(store.busyIDs.isEmpty && !store.composeRunning && !store.showComposeOutput && store.stackFiles.isEmpty,
               "engine off: a refused action leaves nothing busy, open or saved")
        store.applyEngineConfig()
        expectEqual(store.engineStatus, LocalEngineState.off.unavailableMessage, "engine off: daemon.json is not applied")
    }

    @MainActor private static func extensionsWithoutVM() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-ext-state-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExtensionStore(paths: DockzPaths(baseDirectory: root))
        var refusals = 0
        store.reportRefusal = { refusals += 1 }
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        let id = CloudflareExtension.id
        store.engineChanged(available: true)
        store.config.installed[id] = .init(version: "1", installedAt: Date())
        store.config.settings[id] = CloudflareExtension.Account(zone: "acme.com", zoneID: "z", accountID: "a",
                                                                tunnelID: "t").settings
        store.setJoined(true, container: web, extensionID: id)
        store.config.settings[id]?[CloudflareExtension.Account.routedKey] = "web.acme.com"
        store.config.publicRoutes[id] = [ExtensionJoinModel.key(for: web): ["80": PublicRoute(label: "web")]]
        expectEqual(store.publicURLs(web).map(\.url), ["https://web.acme.com"], "extensions: public address while the VM runs")

        store.phases = [id: .notInstalled, TailscaleExtension.id: .working("Downloading…")]
        store.localContainers = [web]
        store.cloudflare.readyConnections = 4
        store.cloudflare.quickURLs = ["web": [80: "https://a.trycloudflare.com"]]
        store.cloudflare.record([web.id: [80: .http]], keeping: [web.id])
        store.cloudflare.signingIn = true
        store.tailscale.update(TailscaleExtension.GuestState(status: nil, serving: [80: "172.17.0.2:80"], fence: []))
        let saved = store.config
        store.engineChanged(available: false)
        expect(store.phase(id) == .unknown && store.localContainers.isEmpty && store.pendingJoins.isEmpty,
               "extensions: a stopped VM leaves no state on the cards")
        expect(store.phase(TailscaleExtension.id).isWorking, "extensions: an install under way ends by itself")
        expect(store.cloudflare.readyConnections == nil && store.cloudflare.quickURLs.isEmpty
               && store.cloudflare.webPorts(of: web.id).isEmpty && store.tailscale.serving.isEmpty,
               "extensions: a stopped VM serves nothing")
        expect(!store.cloudflare.signingIn && store.cloudflare.message != nil, "extensions: an unfinished sign-in ends")
        expect(store.publicURLs(web).isEmpty, "extensions: no public address with the VM down")

        // Signing out needs the VM: refused whole, never half done.
        var gone: Bool?
        store.disconnectCloudflare { gone = $0 }
        expect(gone == false && refusals == 1, "extensions: sign-out refused and reported with the VM down")
        store.setJoined(false, container: web, extensionID: id)
        store.setJoinedPorts([81], container: web, extensionID: id)
        _ = store.setPublicLabel("other", container: web, port: 80)
        store.remove(id)
        expectEqual(refusals, 5, "extensions: every change is refused with the VM down")
        expect(store.config == saved, "extensions: saved choices untouched by a stopped VM")

        // The VM goes away after the click: the account must not be forgotten.
        store.engineChanged(available: true)
        gone = nil
        store.disconnectCloudflare { gone = $0 }
        expect(spin { gone != nil } && gone == false, "extensions: sign-out with no answer from the VM fails")
        expect(store.config == saved && store.cloudflare.busy == nil && store.cloudflare.message != nil,
               "extensions: the account is kept until its tunnel can be taken down")

        // The same for Quick tunnels: they may still make containers public.
        store.config.settings[id] = [CloudflareExtension.modeKey: CloudflareExtension.Mode.quick.rawValue]
        gone = nil
        store.disconnectCloudflare { gone = $0 }
        expect(spin { gone != nil } && gone == false, "extensions: stopping Quick with no answer from the VM fails")
        expect(CloudflareExtension.mode(store.config.settings[id]) == .quick && store.cloudflare.message != nil,
               "extensions: Quick stays on until its tunnels are known to be stopped")
    }
}
