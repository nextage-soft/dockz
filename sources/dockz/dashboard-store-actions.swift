import Foundation

/// What the pages can do to the engine they show. Every action starts at
/// `requireAPI`: with no engine it says so, instead of a click that does
/// nothing. The pages are covered then, so this is for a click that lands
/// just as the engine goes away.
extension DashboardStore {
    /// The shown engine's client, or nil after telling the user why not.
    func requireAPI() -> DockerAPIClient? {
        if let api = apiProvider() { return api }
        lastError = localEngine.unavailableMessage
        return nil
    }

    /// Runs one operation: the busy mark, its error if any, a refresh, then
    /// `then` with whether it worked.
    func run(busyKey: String, errorPrefix: String = "", then: ((Bool) -> Void)? = nil,
             _ operation: (DockerAPIClient, @escaping (String?) -> Void) -> Void) {
        guard let api = requireAPI() else {
            then?(false)
            return
        }
        busyIDs.insert(busyKey)
        let session = engineSession
        operation(api) { [weak self] errorMessage in
            DispatchQueue.main.async {
                guard let self else { return }
                // Told even when another engine is shown by now. The rest
                // belongs to the engine the operation ran on.
                if let errorMessage { self.lastError = errorPrefix + errorMessage }
                if self.engineSession == session {
                    self.busyIDs.remove(busyKey)
                    self.refreshAll()
                }
                then?(errorMessage == nil)
            }
        }
    }

    func containerAction(_ verb: String, _ container: ContainerSummary) {
        run(busyKey: container.id) { api, done in api.containerAction(verb, id: container.id, completion: done) }
    }

    /// One action on several containers: started one after another, oldest
    /// first (a database before what needs it), otherwise all at once.
    func containerActions(_ verb: String, _ containers: [ContainerSummary]) {
        guard !containers.isEmpty, let api = requireAPI() else { return }
        let session = engineSession
        let ids = containers.map(\.id)
        busyIDs.formUnion(ids)
        var failures: [String] = []
        func act(_ container: ContainerSummary, _ done: @escaping () -> Void) {
            // Docker refuses to "start" a paused container.
            let verb = verb == "start" && container.state == "paused" ? "unpause" : verb
            api.containerAction(verb, id: container.id) { error in
                DispatchQueue.main.async {
                    if let error { failures.append("\(container.name): \(error)") }
                    done()
                }
            }
        }
        func finish() {
            if let first = failures.first {
                lastError = failures.count == 1 ? "Could not \(verb) \(first)"
                    : "Could not \(verb) \(failures.count) of \(containers.count) containers. The first: \(first)"
            }
            guard engineSession == session else { return }
            busyIDs.subtract(ids)
            refreshAll()
        }
        if verb == "start" {
            var queue = containers.sorted { $0.created < $1.created }[...]
            func next() {
                guard let container = queue.popFirst() else { return finish() }
                act(container, next)
            }
            next()
        } else {
            var left = containers.count
            containers.forEach { act($0) { left -= 1; if left == 0 { finish() } } }
        }
    }

    func removeContainer(_ container: ContainerSummary) {
        run(busyKey: container.id) { api, done in api.removeContainer(id: container.id, completion: done) }
    }

    func removeImage(_ image: ImageSummary) {
        run(busyKey: image.id) { api, done in api.removeImage(id: image.id, completion: done) }
    }

    func removeVolume(_ volume: VolumeSummary) {
        run(busyKey: volume.id) { api, done in api.removeVolume(name: volume.name, completion: done) }
    }

    func fetchLogs(for container: ContainerSummary, completion: @escaping (String) -> Void) {
        guard let api = apiProvider() else {
            completion(localEngine.unavailableMessage)
            return
        }
        api.fetchLogs(id: container.id) { text in
            DispatchQueue.main.async { completion(text) }
        }
    }

    /// Opens a `docker exec -it` shell for a running container in Terminal.app.
    func openContainerTerminal(_ container: ContainerSummary) {
        guard requireAPI() != nil else { return }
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
}
