import AppKit
import SwiftUI

/// A click on a share control: what must be set up first, what must be
/// confirmed, and which addresses each extension hands out. Every check runs
/// for every extension that shares, both ways round.
extension TestRunner {
    static func extensionShareRequests() {
        MainActor.assumeIsolated {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("dockz-share-requests-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let sharing = ExtensionCatalog.all.filter { $0.share != nil }.map(\.id)
            expectEqual(sharing, [TailscaleExtension.id, CloudflareExtension.id], "share: both extensions have a button")
            let symbols = ExtensionCatalog.all.compactMap(\.share).flatMap { [$0.symbol, $0.sharedSymbol] }
            expect(Set(symbols).count == symbols.count
                   && symbols.allSatisfy { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil },
                   "share: every button has a picture of its own")
            for id in sharing {
                notSetUp(id, root)
                bothWays(id, other: sharing.first { $0 != id }!, root)
            }
            unknownIsNotMissing(root)
            shareLinks(root)
            toggleGoesBack(root)
        }
    }

    @MainActor private static func shareStore(_ root: URL, ready: [String] = []) -> ExtensionStore {
        let store = ExtensionStore(paths: DockzPaths(baseDirectory: root.appendingPathComponent(UUID().uuidString)))
        store.engineChanged(available: true)
        for id in ready {
            store.config.installed[id] = .init(version: "1", installedAt: Date())
            if id == CloudflareExtension.id { store.config.settings[id] = [CloudflareExtension.modeKey: "quick"] }
        }
        return store
    }

    @MainActor private static func notSetUp(_ id: String, _ root: URL) {
        let store = shareStore(root)
        var opened = 0
        store.showExtensionsPage = { opened += 1 }
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        expectEqual(store.shareState(web, extensionID: id), .notSetUp, "share \(id): not installed")
        store.requestJoined(true, container: web, extensionID: id)
        expect(store.sharePrompt?.kind == .setUp && store.sharePrompt?.title.hasSuffix("is not installed") == true
               && !store.isJoined(web, to: id) && store.config.joins[id]?.isEmpty != false,
               "share \(id): a click without the extension says so and joins nothing")
        expectEqual(opened, 0, "share \(id): the page opens only once the user agrees")
        if let prompt = store.sharePrompt { store.acceptSharePrompt(prompt) }
        expect(opened == 1 && store.sharePrompt == nil && !store.isJoined(web, to: id),
               "share \(id): agreeing leads to the Extensions page, nothing is shared")

        store.phases[id] = .working("Downloading…")
        expect(store.setupNeeded(id)?.title.hasSuffix("still being installed") == true, "share \(id): being installed")

        // Its compose label alone shares nothing, and is not shown as on.
        let label = ExtensionJoinModel.label(for: id)
        let labelled = joinedContainer("api", ip: "172.17.0.3", ports: [80], labels: [label: "join"])
        store.imageLabels = [labelled.imageID: [:]]
        expect(!store.isJoined(labelled, to: id) && !store.isJoinedByLabel(labelled, extensionID: id),
               "share \(id): a label without the extension is not shared")

        store.config.installed[id] = .init(version: "1", installedAt: Date())
        store.phases[id] = .missing(version: "1")
        expect(store.setupNeeded(id) != nil, "share \(id): gone from the VM")
        store.phases[id] = .unknown
        if id == TailscaleExtension.id {
            store.tailscale.update(.init(status: .init(backendState: "NeedsLogin", authURL: nil, dnsName: nil,
                                                       addresses: [], tailnet: nil)))
        }
        store.requestJoined(true, container: web, extensionID: id)
        expect(store.sharePrompt?.kind == .setUp && !store.isJoined(web, to: id),
               "share \(id): installed but not signed in leads there too")

        // One that is on already can always be turned off.
        store.sharePrompt = nil
        store.config.joins[id] = [ExtensionJoinModel.key(for: web): .init(ports: nil)]
        store.requestJoined(false, container: web, extensionID: id)
        expect(!store.isJoined(web, to: id) && store.sharePrompt == nil, "share \(id): stopping asks nothing")

        store.engineChanged(available: false)
        store.requestJoined(true, container: web, extensionID: id)
        expect(store.sharePrompt == nil, "share \(id): with the VM down that is what is said, not the set-up")
    }

    @MainActor private static func bothWays(_ id: String, other: String, _ root: URL) {
        let store = shareStore(root, ready: [id, other])
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        let api = joinedContainer("api", ip: "172.17.0.3", ports: [80])
        store.requestJoined(true, container: web, extensionID: other)
        expect(store.isJoined(web, to: other) && store.sharePrompt == nil, "share both: \(other) alone asks nothing")
        store.requestJoined(true, container: api, extensionID: id)
        expect(store.isJoined(api, to: id) && store.sharePrompt == nil, "share both: another container asks nothing")

        store.requestJoined(true, container: web, extensionID: id)
        expect(store.sharePrompt?.kind == .bothWays && store.sharePrompt?.message.contains("web") == true
               && !store.isJoined(web, to: id), "share both: \(id) on top of \(other) asks first")
        let prompt = store.sharePrompt
        store.sharePrompt = nil
        expect(!store.isJoined(web, to: id), "share both: cancel leaves \(id) off")
        if let prompt { store.acceptSharePrompt(prompt) }
        expect(store.isJoined(web, to: id) && store.isJoined(web, to: other) && store.sharePrompt == nil,
               "share both: agreeing turns \(id) on too")

        // Removed while the question was open.
        store.joinsSettled(id, plannedAt: Date())
        store.config.forget(id)
        if let prompt { store.acceptSharePrompt(prompt) }
        expect(store.sharePrompt?.kind == .setUp && !store.isJoined(web, to: id),
               "share both: agreeing after \(id) is gone does not share")

        // Asked for by a compose label counts as shared.
        let label = ExtensionJoinModel.label(for: other)
        let byLabel = shareStore(root, ready: [id, other])
        let labelled = joinedContainer("db", ip: "172.17.0.4", ports: [80], labels: [label: "join"])
        byLabel.imageLabels = [labelled.imageID: [:]]
        byLabel.requestJoined(true, container: labelled, extensionID: id)
        expect(byLabel.sharePrompt?.kind == .bothWays, "share both: asks on top of the label of \(other)")
    }

    @MainActor private static func unknownIsNotMissing(_ root: URL) {
        let store = shareStore(root, ready: [TailscaleExtension.id])
        expect(store.setupNeeded(TailscaleExtension.id) == nil, "share: no word from Tailscale yet is not signed out")
        for state in ["NoState", "Starting", "Running", "NeedsMachineAuth"] {
            store.tailscale.update(.init(status: .init(backendState: state, authURL: nil, dnsName: nil,
                                                       addresses: [], tailnet: nil)))
            expect(store.setupNeeded(TailscaleExtension.id) == nil, "share: Tailscale \(state) is not signed out")
        }
    }

    @MainActor private static func shareLinks(_ root: URL) {
        let store = shareStore(root, ready: [TailscaleExtension.id, CloudflareExtension.id])
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        let key = ExtensionJoinModel.key(for: web)
        for id in [TailscaleExtension.id, CloudflareExtension.id] {
            store.setJoined(true, container: web, extensionID: id)
            expectEqual(store.shareState(web, extensionID: id), .waiting, "share links \(id): none before it is served")
        }
        store.config.nodePorts[TailscaleExtension.id] = [key: ["80": 18080]]
        store.tailscale.update(.init(status: .init(backendState: "Running", authURL: nil, dnsName: "dockz-mac.acme.ts.net",
                                                   addresses: ["100.64.0.8"], tailnet: "acme"),
                                     serving: [18080: "172.17.0.2:80"], fence: []))
        store.cloudflare.quickURLs = [key: [80: "https://a.trycloudflare.com"]]
        let team = store.shareLinks(web, extensionID: TailscaleExtension.id)
        let open = store.shareLinks(web, extensionID: CloudflareExtension.id)
        expectEqual(team, [ShareLink(port: 80, address: "dockz-mac.acme.ts.net:18080")], "share links: the team's")
        expectEqual(team.first?.url?.absoluteString, "http://dockz-mac.acme.ts.net:18080", "share links: the team's opens")
        expectEqual(open.map(\.address), ["https://a.trycloudflare.com"], "share links: the public one, on its own")
        expectEqual(open.first?.url?.absoluteString, "https://a.trycloudflare.com", "share links: the public one opens")
        for id in [TailscaleExtension.id, CloudflareExtension.id] {
            expectEqual(store.shareState(web, extensionID: id), .shared, "share links \(id): shared once served")
            store.joinsSettled(id, plannedAt: Date())
        }
        store.requestJoined(false, container: web, extensionID: CloudflareExtension.id)
        expect(store.shareLinks(web, extensionID: CloudflareExtension.id).isEmpty
               && store.shareLinks(web, extensionID: TailscaleExtension.id) == team,
               "share links: stopping one leaves the other")
    }

    /// The real switch: refused, it must not stay on.
    @MainActor private static func toggleGoesBack(_ root: URL) {
        let store = shareStore(root)
        let web = joinedContainer("web", ip: "172.17.0.2", ports: [80])
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ContainerSharingCard(extensions: store, container: web).frame(width: 500, height: 300))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func switches(_ view: NSView) -> [NSSwitch] {
            ((view as? NSSwitch).map { [$0] } ?? []) + view.subviews.flatMap(switches)
        }
        let found = switches(host)
        expectEqual(found.count, 2, "sharing card: a switch per extension with none installed")
        for control in found {
            store.sharePrompt = nil
            control.performClick(nil)
            _ = spin(1) { control.state == .off && store.sharePrompt != nil }
            expect(control.state == .off && store.sharePrompt?.kind == .setUp,
                   "sharing card: a refused switch goes back to off and says why")
        }
    }
}
