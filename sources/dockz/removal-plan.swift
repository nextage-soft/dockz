import Foundation

/// What a bulk removal deletes, worked out before anything is deleted so the
/// user can read it first. Only what is listed here is removed: Docker's own
/// prune decides again at the moment it runs, and its rules differ from what
/// "unused" says (it takes the networks of stopped containers, which then
/// cannot start, and which volumes it takes depends on the engine's version).
struct RemovalPlan: Identifiable, Equatable {
    enum Kind: CaseIterable {
        // In the order they are removed: a stopped container holds on to its
        // image, networks and volumes.
        case containers, images, buildCache, networks, volumes

        var title: String {
            switch self {
            case .containers: return "Containers"
            case .images: return "Images"
            case .buildCache: return "Build cache"
            case .networks: return "Networks"
            case .volumes: return "Volumes, with their data"
            }
        }
    }

    struct Item: Identifiable, Equatable {
        let kind: Kind
        /// What the engine calls it in a request.
        let reference: String
        let title: String
        let detail: String
        /// Removed although it runs, because the user picked this very one.
        var force = false
        var id: String { "\(kind)/\(reference)" }
    }

    /// What the engine has, read in one go.
    struct Inventory {
        var containers: [ContainerSummary] = []
        var images: [ImageSummary] = []
        var networks: [NetworkSummary] = []
        var volumes: [VolumeSummary] = []
    }

    let id = UUID()
    let items: [Item]
    /// What is left alone although it may look unused, and why.
    let notes: [String]
    /// How the images go: through Docker's prune, which knows about shared
    /// layers and several tags on one image, or each one the user picked.
    enum ImageRemoval { case allUnused, untagged, each }
    let imageRemoval: ImageRemoval

    func items(of kind: Kind) -> [Item] { items.filter { $0.kind == kind } }
    var kinds: [Kind] { Kind.allCases.filter { kind in items.contains { $0.kind == kind } } }
    var deletesData: Bool { items.contains { $0.kind == .volumes || $0.kind == .containers } }

    static func make(_ kinds: Set<Kind>, danglingImagesOnly: Bool = false, from inventory: Inventory) -> RemovalPlan {
        var items: [Item] = [], notes: [String] = []
        // Paused and restarting containers are in use, as Docker sees it too.
        let stopped = inventory.containers.filter(\.isStopped)
        let removed = kinds.contains(.containers) ? Set(stopped.map(\.id)) : []
        let kept = inventory.containers.filter { !removed.contains($0.id) }

        if kinds.contains(.containers) {
            items += stopped.map { .init(kind: .containers, reference: $0.id, title: $0.name, detail: $0.image) }
        }
        if kinds.contains(.images) {
            let used = Set(kept.map(\.imageID))
            items += inventory.images
                .filter { !used.contains($0.id) && ($0.isDangling || !danglingImagesOnly) }
                .map { .init(kind: .images, reference: $0.id, title: $0.isDangling ? "Untagged \($0.shortID)" : $0.repoTag,
                             detail: $0.sizeLabel) }
        }
        if kinds.contains(.buildCache) {
            items.append(.init(kind: .buildCache, reference: "all", title: "All build cache",
                               detail: "The next build starts from scratch"))
        }
        if kinds.contains(.networks) {
            let used = Set(kept.flatMap(\.networkNames))
            items += inventory.networks
                .filter { !$0.isBuiltin && $0.scope == "local" && !used.contains($0.name) }
                .map { .init(kind: .networks, reference: $0.id, title: $0.name, detail: $0.driver) }
        }
        if kinds.contains(.volumes) {
            let used = Set(kept.flatMap(\.volumeNames))
            let unused = inventory.volumes.filter { !used.contains($0.name) }
            items += unused.filter(\.isAnonymous)
                .map { .init(kind: .volumes, reference: $0.name, title: $0.name, detail: $0.driver) }
            // Somebody chose those names: they go only when picked.
            let named = unused.filter { !$0.isAnonymous }.map(\.name).sorted()
            if !named.isEmpty {
                notes.append("Kept: \(named.count) unused \(named.count == 1 ? "volume" : "volumes") with a name "
                             + "(\(named.joined(separator: ", "))). To remove one, tick it on the Volumes page.")
            }
        }
        return RemovalPlan(items: items, notes: notes, imageRemoval: danglingImagesOnly ? .untagged : .allUnused)
    }

    /// Rows the user ticked, whether in use or not. `containers` are all the
    /// engine has, to say what is in use.
    static func chosen(containers picked: [ContainerSummary] = [], images: [ImageSummary] = [],
                       networks: [NetworkSummary] = [], volumes: [VolumeSummary] = [],
                       among containers: [ContainerSummary]) -> RemovalPlan {
        func detail(_ plain: String, usedBy uses: (ContainerSummary) -> Bool) -> String {
            let users = containers.filter(uses).map(\.name)
            return users.isEmpty ? plain : "in use by \(users.joined(separator: ", "))"
        }
        var items = picked.map {
            Item(kind: .containers, reference: $0.id, title: $0.name, detail: $0.isStopped ? $0.image : "running, will be stopped",
                 force: !$0.isStopped)
        }
        items += images.map { image in
            .init(kind: .images, reference: image.id, title: image.isDangling ? "Untagged \(image.shortID)" : image.repoTag,
                  detail: detail(image.sizeLabel) { $0.imageID == image.id })
        }
        items += networks.map { network in
            .init(kind: .networks, reference: network.id, title: network.name,
                  detail: detail(network.driver) { $0.networkNames.contains(network.name) })
        }
        items += volumes.map { volume in
            .init(kind: .volumes, reference: volume.name, title: volume.name,
                  detail: detail(volume.driver) { $0.volumeNames.contains(volume.name) })
        }
        return RemovalPlan(items: items, notes: [], imageRemoval: .each)
    }

    static func == (lhs: RemovalPlan, rhs: RemovalPlan) -> Bool { lhs.id == rhs.id }
}

/// What came of carrying out a plan.
struct RemovalOutcome: Equatable {
    var removed = 0
    /// As Docker reports it, for the kinds it reports (not volumes or containers).
    var freedBytes: UInt64 = 0
    var failures: [String] = []

    var errorMessage: String? {
        guard let first = failures.first else { return nil }
        return failures.count == 1 ? "Not removed: \(first)"
            : "\(failures.count) items were not removed. The first: \(first)"
    }
}
