import Foundation

/// A join change stays pending until a pass that planned with it is done:
/// a second click meanwhile (a double-click) must not undo the first.
extension TestRunner {
    static func extensionJoinPending() {
        MainActor.assumeIsolated {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("dockz-join-pending-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ExtensionStore(paths: DockzPaths(baseDirectory: root))
            store.engineChanged(available: true)
            let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
            let api = joinedContainer("api", ip: "172.17.0.3", ports: [3000])

            for id in [TailscaleExtension.id, CloudflareExtension.id] {
                store.config.installed[id] = .init(version: "1", installedAt: Date())
                let before = Date()
                store.setJoined(true, container: web, extensionID: id)
                expect(store.isJoined(web, to: id), "join pending \(id): the first click joins")
                expect(store.isJoinPending(web, extensionID: id), "join pending \(id): pending until applied")

                store.setJoined(false, container: web, extensionID: id)
                expect(store.isJoined(web, to: id), "join pending \(id): a second click meanwhile is ignored")

                store.joinsSettled(id, plannedAt: before)
                expect(store.isJoinPending(web, extensionID: id),
                       "join pending \(id): a pass planned before the click does not settle it")

                store.joinsSettled(id, plannedAt: Date())
                expect(!store.isJoinPending(web, extensionID: id),
                       "join pending \(id): a pass planned after the click settles it")
                store.setJoined(false, container: web, extensionID: id)
                expect(!store.isJoined(web, to: id), "join pending \(id): the next click leaves")
                store.joinsSettled(id, plannedAt: Date())

                store.setJoinedPorts([3000], container: api, extensionID: id)
                expect(store.isJoinPending(api, extensionID: id), "join pending \(id): a port change is pending too")
                store.joinsSettled(id, plannedAt: Date())
            }

            store.setJoined(true, container: web, extensionID: TailscaleExtension.id)
            store.setJoined(true, container: web, extensionID: CloudflareExtension.id)
            store.joinsSettled(TailscaleExtension.id, plannedAt: Date())
            expect(store.isJoinPending(web, extensionID: CloudflareExtension.id),
                   "join pending: one extension's pass does not settle another's")

            let key = "\(CloudflareExtension.id)|\(ExtensionJoinModel.key(for: web))"
            store.pendingJoins[key] = Date().addingTimeInterval(-ExtensionStore.joinPendingGiveUp - 1)
            expect(!store.isJoinPending(web, extensionID: CloudflareExtension.id),
                   "join pending: a change no pass took frees its control after the give-up time")
            store.expireJoinPending()
            expect(store.pendingJoins[key] == nil, "join pending: expired entries are dropped")
        }
    }
}
