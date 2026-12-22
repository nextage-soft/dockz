import Foundation

/// How an extension shares a container, for every control that offers it.
struct ExtensionShareSpec {
    /// Who can come in, and what the container gets out of it.
    enum Reach {
        /// Members of a private network, which the container can reach too.
        case privateNetwork
        /// Anyone with the address. The container gains nothing.
        case internet
    }

    let reach: Reach
    /// SF Symbols of the button, off and on.
    let symbol: String
    let sharedSymbol: String
    /// "Share in your tailnet".
    let offer: String
    /// "Shared in your tailnet".
    let shared: String
    /// The switch on the container page.
    let toggle: String
    /// "Team link", the button with the addresses.
    let linkTitle: String
}

/// What a click on a share control has to tell or ask before it does anything.
struct SharePrompt: Equatable {
    enum Kind: Equatable {
        /// The extension is not ready: off to the Extensions page.
        case setUp
        /// It would be on the internet and in a private network at once.
        case bothWays
    }

    let kind: Kind
    let extensionID: String
    let container: ContainerSummary
    let title: String
    let message: String
    /// The button that goes on.
    let action: String
}

/// One address a shared container answers on.
struct ShareLink: Equatable, Identifiable {
    let port: Int
    /// What to hand out: "dockz-mac.tail1234.ts.net:8080" or "https://…".
    let address: String

    var id: String { address }
    /// For a browser.
    var url: URL? { URL(string: address.contains("://") ? address : "http://\(address)") }
}

enum ShareState: Equatable {
    /// Not joined, and the extension cannot share anything yet.
    case notSetUp
    case off
    /// Joined, not served yet (not signed in, container stopped, applying).
    case waiting
    case shared
}

/// Every share control goes through here, so what must be set up first and
/// what must be confirmed is the same for each extension and each control.
extension ExtensionStore {
    /// What is missing before the extension can share a container, nil when
    /// nothing is. What is not known yet is not missing.
    func setupNeeded(_ id: String) -> (title: String, message: String)? {
        guard let definition = ExtensionCatalog.definition(id) else { return nil }
        let name = definition.name
        if case .missing = phase(id) {
            return ("\(name) is gone from the VM", "The VM's disk was rebuilt. Install it again on the Extensions page.")
        }
        guard config.installed[id] != nil else {
            if phase(id).isWorking {
                return ("\(name) is still being installed", "Its progress is on the Extensions page.")
            }
            return ("\(name) is not installed", "Install it on the Extensions page first. It is downloaded only when you do.")
        }
        switch id {
        case TailscaleExtension.id where tailscale.status?.backendState == "NeedsLogin":
            return ("\(name) is not signed in", "Sign in to your tailnet on the Extensions page first.")
        case CloudflareExtension.id where CloudflareExtension.mode(config.settings[id]) == nil:
            return ("\(name) is not set up", "Sign in to Cloudflare, or turn on Quick tunnels, on the Extensions page first.")
        default:
            return nil
        }
    }

    func shareLinks(_ container: ContainerSummary, extensionID id: String) -> [ShareLink] {
        guard container.isRunning, isJoined(container, to: id) else { return [] }
        switch id {
        case TailscaleExtension.id:
            guard let status = tailscale.status, status.isRunning else { return [] }
            return tailnetPorts(container).compactMap { entry in
                status.address(port: entry.node).map { ShareLink(port: entry.container, address: $0) }
            }
        case CloudflareExtension.id:
            return publicURLs(container).map { ShareLink(port: $0.container, address: $0.url) }
        default:
            return []
        }
    }

    func shareState(_ container: ContainerSummary, extensionID id: String) -> ShareState {
        guard isJoined(container, to: id) else { return setupNeeded(id) == nil ? .off : .notSetUp }
        return shareLinks(container, extensionID: id).isEmpty ? .waiting : .shared
    }

    /// The user turned a share control on or off. Leaving needs no question.
    /// `bothWaysAccepted`: they were asked, and said yes.
    func requestJoined(_ joined: Bool, container: ContainerSummary, extensionID id: String,
                       bothWaysAccepted: Bool = false) {
        guard joined else { return setJoined(false, container: container, extensionID: id) }
        guard !isJoinPending(container, extensionID: id), allowChange() else { return }
        if let needed = setupNeeded(id) {
            sharePrompt = SharePrompt(kind: .setUp, extensionID: id, container: container,
                                      title: needed.title, message: needed.message, action: "Open Extensions")
            return
        }
        if !bothWaysAccepted, let prompt = bothWaysPrompt(container, adding: id) {
            sharePrompt = prompt
            return
        }
        setJoined(true, container: container, extensionID: id)
    }

    /// Goes on after the prompt. Everything is checked again: the VM or the
    /// extension may be gone since it was shown.
    func acceptSharePrompt(_ prompt: SharePrompt) {
        sharePrompt = nil
        switch prompt.kind {
        case .setUp:
            showExtensionsPage()
        case .bothWays:
            requestJoined(true, container: prompt.container, extensionID: prompt.extensionID, bothWaysAccepted: true)
        }
    }

    /// Each way alone is what the user clicked for. Together they open a
    /// path from the internet, through the container, into the private
    /// network, which neither click says.
    private func bothWaysPrompt(_ container: ContainerSummary, adding id: String) -> SharePrompt? {
        guard let adding = ExtensionCatalog.definition(id)?.share else { return nil }
        let other = ExtensionCatalog.all.first {
            guard let share = $0.share, share.reach != adding.reach else { return false }
            return isJoined(container, to: $0.id)
        }
        guard let share = other?.share else { return nil }
        let now = share.shared.prefix(1).lowercased() + share.shared.dropFirst()
        return SharePrompt(
            kind: .bothWays, extensionID: id, container: container,
            title: "\(adding.offer) as well?",
            message: "\(container.name) is already \(now). With both on, anyone on the internet with its link can open it, "
                + "and it can reach the other machines in your tailnet. If someone breaks into it through the public link, "
                + "they can go on to those machines.",
            action: "Share Both Ways")
    }
}
