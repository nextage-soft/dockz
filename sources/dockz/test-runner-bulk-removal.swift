import Foundation

/// Removing several things at once: the user reads the list first, and only
/// what is on it goes.
extension TestRunner {
    private static let hexName = String(repeating: "0a", count: 32)

    static func bulkRemoval() {
        plansWhatIsUnused()
        MainActor.assumeIsolated {
            removesOnlyWhatWasShown()
            neverPlansFromHalfAnAnswer()
            planDiesWithItsEngine()
            removesTickedRows()
            startsAndStopsSeveral()
            portsSurviveNoAnswer()
        }
    }

    private static func container(_ name: String, _ state: String) -> [String: Any] {
        ["Id": name, "Names": ["/" + name], "Image": name, "ImageID": "sha256:" + name, "State": state, "Status": "",
         "NetworkSettings": ["Networks": [name + "-net": [:]]],
         "Mounts": [["Type": "volume", "Name": name + "-data"]]]
    }

    private static let containers = ["running", "paused", "restarting", "exited", "created", "dead"].map { container($0, $0) }
    private static let images: [[String: Any]] = ["running", "exited"].map { ["Id": "sha256:" + $0, "RepoTags": [$0 + ":1"], "Size": 1] }
        + [["Id": "sha256:tagged", "RepoTags": ["tagged:1"], "Size": 1], ["Id": "sha256:dangling", "RepoTags": [], "Size": 1]]
    private static let networks: [[String: Any]] = ["bridge", "running-net", "exited-net", "free-net"]
        .map { ["Id": $0, "Name": $0, "Driver": "bridge", "Scope": "local"] }
        + [["Id": "nat", "Name": "nat", "Driver": "nat", "Scope": "local"],
           ["Id": "ingress", "Name": "ingress", "Driver": "overlay", "Scope": "swarm"]]
    private static let volumes: [[String: Any]] = [
        ["Name": "running-data", "Labels": ["com.docker.volume.anonymous": ""]],
        ["Name": "exited-data", "Labels": ["com.docker.volume.anonymous": ""]],
        ["Name": "free-anonymous", "Labels": ["com.docker.volume.anonymous": ""]],
        ["Name": hexName], ["Name": "customer-database"],
    ]

    private static func plansWhatIsUnused() {
        let inventory = RemovalPlan.Inventory(
            containers: containers.compactMap(ContainerSummary.init), images: images.compactMap(ImageSummary.init),
            networks: networks.compactMap(NetworkSummary.init), volumes: volumes.compactMap(VolumeSummary.init))
        func plan(_ kinds: Set<RemovalPlan.Kind>, dangling: Bool = false) -> [String] {
            RemovalPlan.make(kinds, danglingImagesOnly: dangling, from: inventory).items.map(\.reference)
        }
        expectEqual(plan([.containers]), ["exited", "created", "dead"], "removal plan: paused and restarting are in use")
        expectEqual(plan([.images]), ["sha256:tagged", "sha256:dangling"], "removal plan: images no container uses")
        expectEqual(plan([.images], dangling: true), ["sha256:dangling"], "removal plan: untagged images only")
        expectEqual(plan([.networks]), ["free-net"],
                    "removal plan: a stopped container keeps its network, Docker's own networks stay")
        expectEqual(plan([.volumes]), ["free-anonymous", hexName], "removal plan: volumes with a name are never swept")
        expect(RemovalPlan.make([.volumes], from: inventory).notes.first?.contains("customer-database") == true,
               "removal plan: says which unused volumes are kept")
        expectEqual(plan([.containers, .images, .networks, .volumes]),
                    ["exited", "created", "dead", "sha256:exited", "sha256:tagged", "sha256:dangling",
                     "exited-net", "free-net", "exited-data", "free-anonymous", hexName],
                    "removal plan: what only removed containers use goes with them")
        expectEqual(plan([]), [], "removal plan: nothing asked, nothing removed")
    }

    private static func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @MainActor private static func makeStore() -> (DashboardStore, FakeDockerEngine) {
        let engine = FakeDockerEngine(["/containers/json": json(containers), "/images/json": json(images),
                                       "/networks": json(networks), "/volumes": json(["Volumes": volumes]),
                                       "/images/prune": "{\"SpaceReclaimed\":5000000000}",
                                       "/networks/free-net": "", "/volumes/free-anonymous": ""])
        let store = DashboardStore()
        let client = DockerAPIClient(endpoint: .unixSocket(path: engine.path))
        store.localAPIProvider = { [unowned store] in store.localEngine.isReady ? client : nil }
        store.localEngineChanged(to: .ready)
        return (store, engine)
    }

    private static func changes(_ engine: FakeDockerEngine) -> [String] { engine.requests.filter { !$0.hasPrefix("GET") } }

    @MainActor private static func removesOnlyWhatWasShown() {
        let (store, engine) = makeStore()
        defer { engine.stop() }
        store.planRemoval([.images, .networks, .volumes])
        expect(spin { store.removalPlan != nil }, "bulk removal: shows the plan")
        expectEqual(changes(engine), [], "bulk removal: nothing is removed before the user confirms")

        // Something else became unused since the list was shown.
        engine.answer("/networks", with: json(networks + [["Id": "late", "Name": "late", "Driver": "bridge", "Scope": "local"]]))
        store.confirmRemoval(reclaim: false)
        expect(spin { !store.removalBusy }, "bulk removal: ends")
        expectEqual(changes(engine), ["POST /images/prune?filters=\(DockerAPIClient.unusedImagesFilter)", "DELETE /networks/free-net",
                                      "DELETE /volumes/free-anonymous", "DELETE /volumes/\(hexName)"],
                    "bulk removal: exactly what was listed, never a network or volume prune")
        expect(store.lastError?.contains(hexName) == true, "bulk removal: names what could not be removed")
        expect(store.cleanupResult.hasPrefix("Removed 4 of 5.") && store.cleanupResult.contains("5.0 GB"),
               "bulk removal: says how much was removed (\(store.cleanupResult))")
        store.confirmRemoval(reclaim: false)
        spin(0.2)
        expectEqual(changes(engine).count, 4, "bulk removal: a plan is carried out once")
    }

    /// Ticked rows: a running container is forced, everything else is not, and
    /// a volume with a name may go because this very one was picked.
    @MainActor private static func removesTickedRows() {
        let (store, engine) = makeStore()
        defer { engine.stop() }
        store.refreshAll()
        expect(spin { store.containers.count == 6 && store.volumes.count == 5 }, "ticked rows: lists read")
        let picked = store.containers.filter { ["running", "exited"].contains($0.name) }
        let plan = RemovalPlan.chosen(containers: picked, images: store.images.filter { $0.id == "sha256:running" },
                                      volumes: store.volumes.filter { $0.name == "customer-database" }, among: store.containers)
        expectEqual(plan.items(of: .images).map(\.detail), ["in use by running"], "ticked rows: says what is in use")
        store.removalPlan = plan
        store.confirmRemoval(reclaim: false)
        expect(spin { !store.removalBusy }, "ticked rows: ends")
        expectEqual(changes(engine), ["DELETE /containers/running?force=true&v=false", "DELETE /containers/exited?force=false&v=false",
                                      "DELETE /images/sha256:running", "DELETE /volumes/customer-database"],
                    "ticked rows: exactly those")
    }

    @MainActor private static func startsAndStopsSeveral() {
        let (store, engine) = makeStore()
        defer { engine.stop() }
        store.refreshAll()
        expect(spin { store.containers.count == 6 }, "several containers: list read")
        engine.answer("/containers/exited/start", with: "")
        engine.answer("/containers/paused/unpause", with: "")
        store.containerActions("start", store.containers.filter { ["exited", "paused", "dead"].contains($0.name) })
        expect(!store.busyIDs.isEmpty && spin { store.busyIDs.isEmpty }, "several containers: busy until all are done")
        expectEqual(Set(changes(engine)), ["POST /containers/exited/start", "POST /containers/paused/unpause", "POST /containers/dead/start"],
                    "several containers: each is asked once, a paused one is unpaused")
        expect(store.lastError?.hasPrefix("Could not start dead") == true, "several containers: one failure does not hide or stop the rest")
        store.containerActions("stop", store.containers.filter { ["running", "restarting"].contains($0.name) })
        expect(spin { store.busyIDs.isEmpty } && changes(engine).count == 5, "several containers: stop reaches each")
        expect(store.lastError?.contains("2 of 2") == true, "several containers: counts the failures")
    }

    /// An engine that does not answer once must not close every port.
    @MainActor private static func portsSurviveNoAnswer() {
        let (_, engine) = makeStore()
        defer { engine.stop() }
        let client = DockerAPIClient(endpoint: .unixSocket(path: engine.path))
        var answers: [Int?] = []
        client.containersWithPorts { answer in DispatchQueue.main.async { answers.append(answer?.all.count) } }
        spin { answers.count == 1 }
        engine.answer("/containers/json", with: nil)
        client.containersWithPorts { answer in DispatchQueue.main.async { answers.append(answer?.all.count) } }
        spin { answers.count == 2 }
        expectEqual(answers, [6, nil], "published ports: no answer is not the same as no ports")
    }

    /// Without the container list every volume would look unused.
    @MainActor private static func neverPlansFromHalfAnAnswer() {
        for path in ["/containers/json", "/images/json", "/networks", "/volumes"] {
            let (store, engine) = makeStore()
            engine.answer(path, with: nil)
            store.planRemoval([.volumes])
            expect(spin { !store.removalBusy }, "bulk removal: gives up without \(path)")
            expect(store.removalPlan == nil && store.lastError != nil, "bulk removal: no plan without \(path)")
            engine.stop()
        }
    }

    @MainActor private static func planDiesWithItsEngine() {
        let (store, engine) = makeStore()
        defer { engine.stop() }
        store.planRemoval([.volumes])
        expect(spin { store.removalPlan != nil }, "bulk removal: plan shown before the switch")
        store.localEngineChanged(to: .off)
        store.localEngineChanged(to: .ready)
        expect(store.removalPlan == nil, "bulk removal: a plan does not outlive its engine")
        store.confirmRemoval(reclaim: false)
        spin(0.2)
        expectEqual(changes(engine), [], "bulk removal: nothing is removed on another engine")
    }
}
