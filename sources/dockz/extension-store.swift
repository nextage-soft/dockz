import Foundation

/// What the Mac remembers about extensions, in <data root>/extensions.json.
/// The VM holds the programs and their state. This file holds only the
/// user's choices, so a rebuilt VM disk can be brought back from it.
struct ExtensionsConfig: Codable, Equatable {
    struct Installed: Codable, Equatable {
        var version: String
        var installedAt: Date
    }

    var installed: [String: Installed] = [:]
    /// extension id → join key → selection (see ExtensionJoinModel).
    var joins: [String: [String: ExtensionJoinModel.Selection]] = [:]
    /// extension id → join key → container port → port given on the
    /// extension's side (Tailscale node port), kept so URLs stay the same.
    var nodePorts: [String: [String: [String: Int]]] = [:]
    /// extension id → setting → value, e.g. Tailscale's login server.
    var settings: [String: [String: String]] = [:]
    /// extension id → join key → container port → public address
    /// (Cloudflare hostname), kept so URLs stay the same.
    var publicRoutes: [String: [String: [String: PublicRoute]]] = [:]
    /// extension id → the newest version known and what was done about it.
    var updates: [String: UpdateRecord] = [:]
    /// Install new versions without asking.
    var autoUpdate = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        installed = try container.decodeIfPresent([String: Installed].self, forKey: .installed) ?? [:]
        joins = try container.decodeIfPresent([String: [String: ExtensionJoinModel.Selection]].self,
                                              forKey: .joins) ?? [:]
        nodePorts = try container.decodeIfPresent([String: [String: [String: Int]]].self,
                                                  forKey: .nodePorts) ?? [:]
        settings = try container.decodeIfPresent([String: [String: String]].self, forKey: .settings) ?? [:]
        publicRoutes = try container.decodeIfPresent([String: [String: [String: PublicRoute]]].self,
                                                     forKey: .publicRoutes) ?? [:]
        updates = try container.decodeIfPresent([String: UpdateRecord].self, forKey: .updates) ?? [:]
        autoUpdate = try container.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? false
    }

    static func load(from url: URL) -> ExtensionsConfig {
        guard let data = try? Data(contentsOf: url) else { return ExtensionsConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ExtensionsConfig.self, from: data)) ?? ExtensionsConfig()
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// Forgets an extension entirely: removing it is a clean slate.
    mutating func forget(_ id: String) {
        installed[id] = nil
        joins[id] = nil
        nodePorts[id] = nil
        settings[id] = nil
        publicRoutes[id] = nil
        updates[id] = nil
    }
}

/// Installs, reports on and removes extensions in the Docker VM.
/// One operation at a time (a serial queue), each step shown on the card.
@MainActor
final class ExtensionStore: ObservableObject {
    enum Phase: Equatable {
        /// The VM has not been asked yet (or is not running).
        case unknown
        case notInstalled
        case working(String)
        case installed(ExtensionGuestScripts.Status)
        /// Installed before, gone from the VM now (its disk was rebuilt).
        case missing(version: String)

        var isWorking: Bool {
            if case .working = self { return true }
            return false
        }
    }

    @Published var phases: [String: Phase] = [:]
    /// The local engine is ready. Only `engineChanged` sets it.
    @Published var vmReachable = false
    /// Counts the VM's comings and goings: an answer asked for under an
    /// earlier number describes a VM that is gone and is dropped.
    var session = 0
    /// Tells the user why a change was refused.
    var reportRefusal: () -> Void = {}
    /// Brings the Extensions page up.
    var showExtensionsPage: () -> Void = {}
    /// What the last click on a share control has to tell or ask first.
    @Published var sharePrompt: SharePrompt?
    @Published var config: ExtensionsConfig
    /// Extensions whose programs are being changed in the VM right now. The
    /// join passes leave them alone: asking for their status may restart
    /// them. Only for that part, not while a new version downloads: a
    /// container the user stops sharing meanwhile must stop at once.
    var switching: Set<String> = []
    /// extension id → how often its programs changed. What was asked about
    /// one before a change does not describe it after.
    var changes: [String: Int] = [:]
    /// extension id → what went wrong with (or came of) the last thing done
    /// to it, shown on its card. Not a phase: a phase is what the VM says,
    /// renewed every few seconds.
    @Published var notices: [String: String] = [:]
    /// Tells the user something while no window may be open.
    var notify: (_ title: String, _ body: String) -> Void = { _, _ in }
    let updateChecker = UpdateChecker()
    /// Background work → when it was last tried (see extension-updates.swift).
    var triedAt: [String: Date] = [:]
    /// Labels of images whose containers ask to join (see ExtensionJoinModel).
    @Published var imageLabels: ExtensionJoinModel.ImageLabels = [:]

    /// The local engine, for the join sync (which runs with no window open).
    var apiProvider: () -> DockerAPIClient? = { nil }
    var joinSyncRunning = false
    var joinSyncStartedAt = Date.distantPast
    var lastJoinLog = ""
    var joinSyncTimer: Timer?
    var joinSyncObserver: NSObjectProtocol?
    var joinSyncDebounce: Timer?
    /// Join changes the VM has not taken yet (see extension-join-pending.swift).
    @Published var pendingJoins: [String: Date] = [:]
    /// The last local container list the sync saw, for the UI.
    @Published var localContainers: [ContainerSummary] = []

    /// The local VM's guest shell (2378 and 2381), nil when it is not running.
    var shellProvider: () -> DockerAPIClient.VsockConnect? = { nil } {
        didSet { tailscale.shellProvider = shellProvider }
    }
    /// Sign-in and status of the Tailscale extension.
    let tailscale = TailscaleController()
    /// Account, tunnel and probe state of the Cloudflare Tunnel extension.
    let cloudflare = CloudflareState()

    let paths: DockzPaths
    let queue = DispatchQueue(label: "com.nextagesoft.dockz.extensions", qos: .userInitiated)

    init(paths: DockzPaths = DockzPaths()) {
        self.paths = paths
        config = ExtensionsConfig.load(from: paths.extensionsConfig)
        tailscale.shellForChange = { [weak self] in self?.shellForChange() }
    }

    func phase(_ id: String) -> Phase {
        phases[id] ?? .unknown
    }

    // MARK: - Status

    static let statusRetry: TimeInterval = 5

    func refresh() {
        guard vmReachable, let connect = shellProvider() else { return }
        let asked = session, changesThen = changes
        let steady = ExtensionCatalog.all.filter { !switching.contains($0.id) }
        queue.async { [weak self] in
            let output = Self.runShell(ExtensionGuestScripts.status(steady), connect: connect)
            DispatchQueue.main.async {
                guard let self, self.session == asked else { return }
                guard let output else {
                    // Busy guest: ask again while a card knows nothing yet.
                    guard ExtensionCatalog.all.contains(where: { self.phase($0.id) == .unknown }) else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusRetry) { [weak self] in
                        if self?.session == asked { self?.refresh() }
                    }
                    return
                }
                if self.applyStatuses(output, since: changesThen)[TailscaleExtension.id]?.service == .running { self.tailscale.refresh() }
            }
        }
    }

    /// Nothing changes the extension's programs now, or has since `then`.
    func isSteady(_ id: String, since then: [String: Int]) -> Bool {
        !switching.contains(id) && changes[id] == then[id]
    }

    /// Updates cards from a status script's output and returns what it says.
    /// An extension without a line was not asked about: that says nothing,
    /// least of all that it is gone.
    @discardableResult
    func applyStatuses(_ output: String, since changesThen: [String: Int]) -> [String: ExtensionGuestScripts.Status] {
        let statuses = ExtensionGuestScripts.parseStatus(output).filter { isSteady($0.key, since: changesThen) }
        for (id, status) in statuses where !phase(id).isWorking {
            let phase = Self.phase(status: status, remembered: config.installed[id])
            if phases[id] != phase { phases[id] = phase }
        }
        followVersions(statuses)
        return statuses
    }

    /// Combines what the VM reports with what the Mac remembers.
    nonisolated static func phase(status: ExtensionGuestScripts.Status?,
                                  remembered: ExtensionsConfig.Installed?) -> Phase {
        if let status, status.version != nil { return .installed(status) }
        if let remembered { return .missing(version: remembered.version) }
        return .notInstalled
    }

    // MARK: - Remove

    func remove(_ id: String) {
        guard ExtensionCatalog.definition(id) != nil, !phase(id).isWorking,
              let connect = shellForChange() else { return }
        // Nothing public may outlive the extension: its tunnel and DNS
        // records at Cloudflare go first, and Quick processes (on tmpfs,
        // outside the extension's folder) stop.
        if id == CloudflareExtension.id, CloudflareExtension.mode(config.settings[id]) != nil {
            phases[id] = .working("Stopping the tunnel…")
            disconnectCloudflare { [weak self] gone in
                self?.phases[id] = .unknown
                // Not taken down (its card says why): the extension stays,
                // it is what can still take it down.
                if gone { self?.remove(id) } else { self?.refresh() }
            }
            return
        }
        // A browser sign-in still waiting runs from /run too.
        if id == CloudflareExtension.id, cloudflare.signingIn { cancelCloudflareSignIn() }
        phases[id] = .working("Removing…")
        beginChange(id)
        let cache = paths.extensionCache
        queue.async { [weak self] in
            let output = Self.runShell(ExtensionGuestScripts.remove(id), connect: connect)
            let removed = output.map(ExtensionGuestScripts.parseRemoved) ?? false
            Self.deleteCachedDownloads(of: id, in: cache)
            HostLog.write("extensions: removing \(id) \(removed ? "done" : "failed")")
            DispatchQueue.main.async {
                guard let self else { return }
                self.endChange(id)
                guard removed else {
                    self.notices[id] = "Not removed: \(StoreError.noAnswer.localizedDescription)"
                    self.phases[id] = .unknown
                    return self.refresh()
                }
                self.config.forget(id)
                self.notices[id] = nil
                self.saveConfig()
                self.phases[id] = .notInstalled
            }
        }
    }

    // MARK: - Helpers

    func beginChange(_ id: String) {
        switching.insert(id)
        changes[id, default: 0] += 1
    }

    func endChange(_ id: String) {
        switching.remove(id)
        changes[id, default: 0] += 1
    }

    enum StoreError: LocalizedError {
        case noAnswer
        case serviceDidNotStart(String)
        case refused(String)

        var errorDescription: String? {
            switch self {
            case .noAnswer: return "The VM did not answer. Is it running?"
            case .serviceDidNotStart(let id):
                return "Installed, but it does not work. Its log is /var/log/dockz-ext.\(id).log in the VM."
            case .refused(let why): return "The VM refused the new version: \(why)."
            }
        }
    }

    func saveConfig() {
        do {
            try config.save(to: paths.extensionsConfig)
        } catch {
            HostLog.write("extensions: could not save \(paths.extensionsConfig.path): \(error.localizedDescription)")
        }
    }

    /// Leftover downloads of an extension (a crash between download and
    /// delete). Matches "<id>-<version>" only, never another extension.
    nonisolated static func deleteCachedDownloads(of id: String, in cache: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
        for name in names where name.hasPrefix("\(id)-") {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
        }
    }

    /// Blocking wrapper over GuestShellRunner for the store's serial queue.
    nonisolated static func runShell(_ script: String, connect: @escaping DockerAPIClient.VsockConnect) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var output: String?
        GuestShellRunner.run(script: script, connect: connect) { result in
            output = result
            semaphore.signal()
        }
        semaphore.wait()
        return output
    }
}
