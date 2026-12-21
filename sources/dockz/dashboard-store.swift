import Foundation
import Combine

/// Observable state behind the dashboard window. All published mutations on
/// the main actor; Docker API calls hop back via DispatchQueue.main.
@MainActor
final class DashboardStore: ObservableObject {
    struct HostActions {
        var restartVM: (DockzSettings) -> Void
        var currentSettings: () -> DockzSettings
        var startVM: () -> Void = {}
        var stopVM: () -> Void = {}
        var storagePath: () -> String = { "~/.dockz" }
        var changeStorage: (URL) -> Void = { _ in }
        var resetStorage: () -> Void = {}
        var snapshots: () -> [DiskSnapshot] = { [] }
        var createSnapshot: (String) -> Void = { _ in }
        var restoreSnapshot: (String) -> Void = { _ in }
        var deleteSnapshot: (String) -> Void = { _ in }
        /// Saves the VM time zone ("" = follow the Mac) and applies it live;
        /// completion carries an error text or nil.
        var applyTimeZone: (String, @escaping (String?) -> Void) -> Void = { _, done in done(nil) }
        /// Saves the network auto-repair switch and applies it live.
        var setNetworkAutoRepair: (Bool) -> Void = { _ in }
    }

    @Published var containers: [ContainerSummary] = []
    @Published var images: [ImageSummary] = []
    @Published var volumes: [VolumeSummary] = []
    @Published var networks: [NetworkSummary] = []
    @Published var engineReady = false
    @Published var busyIDs: Set<String> = []
    @Published var lastError: String?

    // Detail page state
    @Published var selectedContainer: ContainerSummary?
    @Published var containerDetail: ContainerDetail?
    @Published var containerStats: ContainerStats?
    @Published var detailInspectJSON = ""
    @Published var detailLogs = ""
    @Published var detailTab = 0

    // Engine (daemon.json) state
    @Published var engineConfigText = "{}"
    @Published var engineStatus = ""

    // Base system info (Settings page, read live from the guest)
    @Published var baseSystem: [String: String] = [:]

    // Disk reclaim (fstrim in the guest → APFS hole punch on the host)
    @Published var reclaimBusy = false
    @Published var reclaimResult = ""

    // Clean up (prune images / build cache / …, then reclaim)
    @Published var cleanupBusy = false
    @Published var cleanupResult = ""

    /// Live VM state, pushed by the AppDelegate the moment it changes.
    /// (The pull-based `hostActions.vmStateLabel` closure only re-rendered on
    /// the 4-second refresh timer, so Stop/Restart showed no feedback.)
    @Published var vmDisplayState = "Stopped"
    /// What DockZ is doing to the stopped VM's disk (shrinking it to the
    /// limit), or nil. Pushed with vmDisplayState.
    @Published var diskMaintenance: String?

    /// Full-window overlay while the VM transitions, so a Stop/Restart click
    /// has visible effect immediately.
    var vmTransitionLabel: String? {
        if let diskMaintenance { return diskMaintenance }
        switch vmDisplayState {
        case "Starting…": return "Starting the engine…"
        case "Stopping…": return "Stopping the engine…"
        default: return nil
        }
    }

    // Compose stacks
    @Published var stackFiles: [StackEntry] = []
    @Published var composeOutput = ""
    @Published var composeTitle = ""
    @Published var composeRunning = false
    @Published var showComposeOutput = false

    /// Set to steer the dashboard to a section (e.g. Settings… menu item).
    @Published var requestedSection: DashboardRootView.Section?

    /// Opens a `docker exec -it` shell for a running container in Terminal.app.
    func openContainerTerminal(_ container: ContainerSummary) {
        guard let docker = DockerCLI.resolve() else {
            lastError = "Docker CLI not found. Install it from Settings → Docker CLI."
            return
        }
        var environment = currentEndpoint.cliEnvironment
        if let configDirectory = docker.configDirectory {
            environment["DOCKER_CONFIG"] = configDirectory
        }
        // Windows containers have no /bin/sh; cmd.exe ships in every Windows image.
        let shell = engineInfo?.isWindows == true
            ? ["cmd"]
            : ["/bin/sh", "-c", "[ -x /bin/bash ] && exec bash || exec sh"]
        let host = environments.selected.map { " on \($0.name)" } ?? ""
        TerminalLauncher.launch(TerminalCommand(
            title: container.name,
            subtitle: "docker exec\(host) — \(container.image)",
            executable: docker.path,
            arguments: ["exec", "-it", container.name] + shell,
            environment: environment
        ))
    }

    struct ImageInspectPayload: Identifiable {
        let id: String
        let title: String
        let json: String
    }
    @Published var imageInspect: ImageInspectPayload?
    @Published var editPayload: EditContainerPayload?
    @Published var duplicatePayload: DuplicatePayload?

    /// The local VM's client and guest shell (set by the AppDelegate). Views
    /// call `apiProvider()` / `shellProvider()`, which follow the selected
    /// environment.
    var localAPIProvider: () -> DockerAPIClient? = { nil }
    var localShellProvider: () -> DockerAPIClient.VsockConnect? = { nil }
    let environments = EnvironmentStore()
    /// `/info` of the engine currently shown (any environment).
    @Published var engineInfo: EngineInfo?

    func apiProvider() -> DockerAPIClient? {
        if let environment = environments.selected { return environments.client(for: environment) }
        return localAPIProvider()
    }

    /// The guest shell exists only for the local VM; remote engines have none.
    func shellProvider() -> DockerAPIClient.VsockConnect? {
        environments.isLocal ? localShellProvider() : nil
    }

    /// " on <environment>" when a remote engine is shown, else "". Appended to
    /// every destructive confirmation so it names the host it will hit.
    var targetSuffix: String {
        environments.selected.map { " on \($0.name)" } ?? ""
    }

    /// Endpoint the docker CLI (compose, exec shells) should target.
    var currentEndpoint: DockerEndpoint {
        environments.selected?.endpoint() ?? .vsock({ _, _ in })
    }

    /// Points every tab at another engine: drop what belongs to the old one
    /// (lists, open detail, monitor baselines) and reload from the new one.
    func switchEnvironment(to id: UUID?) {
        guard id != environments.selectedID else { return }
        // A TLS environment's key is used only after the owner confirms with
        // Touch ID; stay on the current environment until then.
        if let target = environments.environments.first(where: { $0.id == id }), target.kind == .tls,
           !TLSClientKeyVault.shared.isUnlocked(target.id) {
            environments.unlock(target) { [weak self] failure in
                if let failure {
                    self?.lastError = "\(target.name): \(failure)"
                } else {
                    self?.switchEnvironment(to: target.id)
                }
            }
            return
        }
        closeDetail()
        containers = []; images = []; volumes = []; networks = []
        engineInfo = nil
        lastError = nil
        monitor.resetForEnvironmentChange()
        environments.select(id)
        if let environment = environments.selected { environments.check(environment) }
        refreshAll()
    }
    var hostActions: HostActions?
    let registries = RegistryStore()
    let machineManager = MachineManager()
    let monitor = MonitorStore()

    /// X-Registry-Auth for pulling `imageRef`, when a registry is configured.
    func pullAuthHeader(forImageRef imageRef: String) -> String? {
        guard let credentials = registries.credentials(forImageRef: imageRef) else { return nil }
        return RegistryAuth.authHeader(
            username: credentials.entry.username,
            password: credentials.password,
            serverAddress: credentials.entry.dockerServerAddress
        )
    }

    private var refreshTimer: Timer?
    private var activityObserver: NSObjectProtocol?
    private var activityDebounce: Timer?

    // MARK: - Refresh

    /// Safety-net poll. Every API call opens a fresh vsock connection and the
    /// guest kernel's vsock path is where it failed (2026-10-02), so the
    /// local engine refreshes on its Docker events instead; remote engines
    /// have no event stream here and rely on this interval plus refreshes
    /// after DockZ's own actions.
    static let refreshInterval: TimeInterval = 15

    func startAutoRefresh() {
        refreshAll()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
        guard activityObserver == nil else { return }
        activityObserver = NotificationCenter.default.addObserver(
            forName: DockerBringupCoordinator.engineActivity, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleActivityRefresh() }
        }
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        activityDebounce?.invalidate()
        if let activityObserver { NotificationCenter.default.removeObserver(activityObserver) }
        activityObserver = nil
    }

    /// Bursts of events (compose up = dozens) collapse into one refresh.
    private func scheduleActivityRefresh() {
        guard environments.isLocal else { return }
        activityDebounce?.invalidate()
        activityDebounce = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
    }

    func refreshAll() {
        guard let api = apiProvider() else {
            engineReady = false
            containers = []; images = []; volumes = []
            return
        }
        engineReady = true
        if selectedContainer != nil { reloadDetail() }
        let shownEnvironment = environments.selectedID
        api.engineInfo { [weak self] info, _ in
            DispatchQueue.main.async {
                // Ignore a late answer from the engine we just switched away from.
                guard let self, self.environments.selectedID == shownEnvironment else { return }
                if self.engineInfo != info { self.engineInfo = info }
            }
        }
        api.listAllContainers { [weak self] list in
            DispatchQueue.main.async { if self?.containers != list { self?.containers = list } }
        }
        api.listImages { [weak self] list in
            DispatchQueue.main.async { if self?.images != list { self?.images = list } }
        }
        api.listVolumes { [weak self] list in
            DispatchQueue.main.async { if self?.volumes != list { self?.volumes = list } }
        }
        api.listNetworks { [weak self] list in
            DispatchQueue.main.async { if self?.networks != list { self?.networks = list } }
        }
    }

    // MARK: - Actions

    func run(busyKey: String, _ operation: (DockerAPIClient, @escaping (String?) -> Void) -> Void) {
        guard let api = apiProvider() else { return }
        busyIDs.insert(busyKey)
        operation(api) { [weak self] errorMessage in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busyIDs.remove(busyKey)
                if let errorMessage { self.lastError = errorMessage }
                self.refreshAll()
            }
        }
    }

    func containerAction(_ verb: String, _ container: ContainerSummary) {
        run(busyKey: container.id) { api, done in api.containerAction(verb, id: container.id, completion: done) }
    }

    func removeContainer(_ container: ContainerSummary) {
        run(busyKey: container.id) { api, done in api.removeContainer(id: container.id, completion: done) }
    }

    func removeImage(_ image: ImageSummary) {
        run(busyKey: image.id) { api, done in api.removeImage(id: image.id, completion: done) }
    }

    func pruneImages() {
        run(busyKey: "prune-images") { api, done in api.pruneImages(completion: done) }
    }

    func removeVolume(_ volume: VolumeSummary) {
        run(busyKey: volume.id) { api, done in api.removeVolume(name: volume.name, completion: done) }
    }

    func pruneVolumes() {
        run(busyKey: "prune-volumes") { api, done in api.pruneVolumes(completion: done) }
    }

    func fetchLogs(for container: ContainerSummary, completion: @escaping (String) -> Void) {
        guard let api = apiProvider() else {
            completion("(engine offline)")
            return
        }
        api.fetchLogs(id: container.id) { text in
            DispatchQueue.main.async { completion(text) }
        }
    }
}
