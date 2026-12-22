import Foundation

/// Which containers an extension should serve. Pure logic, so the network
/// side (Tailscale serve, Cloudflare ingress) can apply only differences.
///
/// A join is remembered by a key that survives the container being
/// recreated: compose project and service for compose containers (a new
/// `docker compose up` makes a new container ID and sometimes a new name),
/// the container name otherwise. Nothing is joined by default. A container
/// joins only when the user chose it or its compose file asks with the
/// extension's label (`dockz.tailscale=join`), which is the user's choice
/// written down.
///
/// Docker hands a container its image's labels too, so a pulled image could
/// ask to be made public. A label counts only when the container has it and
/// its image does not: then somebody who ran the container wrote it.
enum ExtensionJoinModel {
    static let labelValue = "join"

    static func label(for extensionID: String) -> String {
        ExtensionCatalog.definition(extensionID)?.label ?? "dockz.\(extensionID)"
    }

    /// Image ID → the labels its image has. An image not in here has not
    /// been looked up, or is gone: its containers' labels do not count.
    typealias ImageLabels = [String: [String: String]]

    static func asks(_ container: ContainerSummary, extensionID: String, images: ImageLabels) -> Bool {
        let label = label(for: extensionID)
        guard container.labels[label]?.lowercased() == labelValue,
              let image = images[container.imageID] else { return false }
        return image[label]?.lowercased() != labelValue
    }

    /// Images to look up before the labels of `containers` can be judged.
    static func unknownImages(containers: [ContainerSummary], extensionIDs: [String],
                              images: ImageLabels) -> [String] {
        let labels = extensionIDs.map(label)
        return Set(containers.filter { container in
            images[container.imageID] == nil
                && labels.contains { container.labels[$0]?.lowercased() == labelValue }
        }.map(\.imageID)).sorted()
    }

    /// "compose:<project>/<service>" or "container:<name>".
    static func key(for container: ContainerSummary) -> String {
        key(name: container.name, project: container.composeProject, service: container.composeService)
    }

    static func key(name: String, project: String?, service: String?) -> String {
        if let project, !project.isEmpty, let service, !service.isEmpty {
            return "compose:\(project)/\(service)"
        }
        return "container:\(name)"
    }

    /// What the user picked for one container. `ports` nil means every port
    /// the container declares, and new ones it declares later.
    struct Selection: Codable, Equatable {
        var ports: [Int]?
    }

    /// One running container the extension should serve, and on which ports.
    struct Target: Equatable, Hashable {
        let containerID: String
        let key: String
        /// nil = all declared ports.
        let ports: [Int]?
    }

    /// Running containers the extension should serve. A saved selection
    /// wins over the label, so a user's port choice is kept. Containers that
    /// are not running are left out, they have nothing to serve.
    static func targets(extensionID: String, containers: [ContainerSummary],
                        selections: [String: Selection], images: ImageLabels) -> [Target] {
        containers.compactMap { container in
            guard container.isRunning else { return nil }
            let key = key(for: container)
            if let selection = selections[key] {
                return Target(containerID: container.id, key: key, ports: selection.ports?.sorted())
            }
            if asks(container, extensionID: extensionID, images: images) {
                return Target(containerID: container.id, key: key, ports: nil)
            }
            return nil
        }.sorted { $0.key < $1.key }
    }

    /// Keys joined to the extension whether or not their container runs:
    /// the user's selections, and containers in the list whose label asks.
    /// A key here with nothing to serve is down for now, not left.
    static func joinedKeys(extensionID: String, containers: [ContainerSummary],
                           selections: [String: Selection], images: ImageLabels) -> Set<String> {
        let labelled = containers.filter { asks($0, extensionID: extensionID, images: images) }.map { key(for: $0) }
        return Set(selections.keys).union(labelled)
    }

    /// What to add and remove to go from what is applied to what is wanted.
    /// A target whose ports changed is removed and added again.
    static func difference(applied: [Target], wanted: [Target]) -> (add: [Target], remove: [Target]) {
        let old = Set(applied), new = Set(wanted)
        return (wanted.filter { !old.contains($0) }, applied.filter { !new.contains($0) })
    }
}
