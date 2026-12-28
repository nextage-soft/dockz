import AppKit

/// Menu bar UI: a status item whose menu is rebuilt from the current state.
@MainActor
final class StatusMenuController: NSObject {
    struct Actions {
        var openDashboard: () -> Void
        var openExtensions: () -> Void
        var openAppUpdate: () -> Void
        var openVMResources: () -> Void
        var startVM: () -> Void
        var stopVM: () -> Void
        var useDockerContext: () -> Void
        var openConsoleLog: () -> Void
        var openDataFolder: () -> Void
        var quit: () -> Void
    }

    struct DisplayState {
        var vmState: VMState = .stopped
        var dockerReady = false
        var guestIP: String?
        var forwardedPorts: [UInt16] = []
        var rosettaAvailable = false
        var diskImageMissing = false
        /// Set while DockZ works on the stopped VM's disk (shrinking it to the
        /// limit): the VM must not start and the menu says why.
        var diskMaintenance: String?

        var engine: LocalEngineState {
            .make(vm: vmState, dockerReady: dockerReady, maintenance: diskMaintenance)
        }
    }

    /// Asked each time the menu opens: shares and updates change without
    /// the VM's state changing.
    var extensionSummary: () -> ExtensionMenuSummary = { .init() }

    /// A newer DockZ, nil when there is none to tell about.
    var appUpdate: () -> String? = { nil }

    /// VMs about to run out of memory or disk, one line each.
    var resourceWarnings: () -> [VMResourceWarning] = { [] }

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let actions: Actions
    private var display = DisplayState()

    init(actions: Actions) {
        self.actions = actions
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = statusItem.button {
            button.image = BrandContainerIcon.statusItemImage()
        }
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()
    }

    func update(_ newState: DisplayState) {
        display = newState
        rebuildMenu()
    }

    // MARK: - Menu construction

    private func rebuildMenu() {
        menu.removeAllItems()
        menu.addItem(infoItem(title: "\(AppInfo.name) \(AppInfo.versionLong)"))
        if let version = appUpdate() {
            menu.addItem(actionItem(title: "Update DockZ to \(version)…", action: #selector(openAppUpdate)))
        }
        menu.addItem(.separator())
        let dashboardItem = actionItem(title: "Open Dashboard…", action: #selector(openDashboard))
        dashboardItem.keyEquivalent = "d"
        menu.addItem(dashboardItem)
        menu.addItem(.separator())
        menu.addItem(infoItem(title: "VM: \(vmStateLabel)"))
        for warning in resourceWarnings() {
            menu.addItem(actionItem(title: "⚠️ \(warning.title)…", action: #selector(openVMResources)))
        }
        if display.diskImageMissing {
            menu.addItem(infoItem(title: "Disk image missing — run guest/build-guest-image.sh"))
        }
        menu.addItem(infoItem(title: "Docker: \(dockerLabel)"))
        if let guestIP = display.guestIP {
            menu.addItem(infoItem(title: "Guest IP: \(guestIP)"))
        }
        if !display.forwardedPorts.isEmpty {
            let ports = display.forwardedPorts.map(String.init).joined(separator: ", ")
            menu.addItem(infoItem(title: "Forwarded ports: \(ports)"))
        }
        menu.addItem(infoItem(title: "Rosetta (amd64): \(display.rosettaAvailable ? "available" : "not installed")"))
        let extensions = extensionSummary()
        if let shared = extensions.sharedTitle {
            menu.addItem(actionItem(title: shared, action: #selector(openExtensions)))
        }
        for title in extensions.updateTitles {
            menu.addItem(actionItem(title: title, action: #selector(openExtensions)))
        }
        menu.addItem(.separator())

        switch display.vmState {
        case .stopped, .failed:
            if let maintenance = display.diskMaintenance {
                menu.addItem(infoItem(title: maintenance))
            } else {
                menu.addItem(actionItem(title: "Start VM", action: #selector(startVM), enabled: !display.diskImageMissing))
            }
        case .starting, .stopping:
            menu.addItem(infoItem(title: display.vmState == .starting ? "Starting…" : "Stopping…"))
        case .running:
            menu.addItem(actionItem(title: "Stop VM", action: #selector(stopVM)))
        }
        menu.addItem(actionItem(title: "Use \"dockz\" Docker Context", action: #selector(useContext), enabled: display.engine.isReady))
        menu.addItem(.separator())
        menu.addItem(actionItem(title: "Open Console Log", action: #selector(openConsoleLog)))
        menu.addItem(actionItem(title: "Open ~/.dockz Folder", action: #selector(openDataFolder)))
        menu.addItem(.separator())
        menu.addItem(actionItem(title: "Quit DockZ", action: #selector(quit)))
    }

    private var vmStateLabel: String {
        switch display.vmState {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .stopping: return "Stopping…"
        case .failed(let message): return "Failed — \(message)"
        }
    }

    private var dockerLabel: String {
        guard display.vmState == .running else { return "Offline" }
        return display.dockerReady ? "Ready" : "Waiting for engine…"
    }

    private func infoItem(title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(title: String, action: Selector, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    // MARK: - Actions

    @objc private func openDashboard() { actions.openDashboard() }
    @objc private func openExtensions() { actions.openExtensions() }
    @objc private func openAppUpdate() { actions.openAppUpdate() }
    @objc private func openVMResources() { actions.openVMResources() }
    @objc private func startVM() { actions.startVM() }
    @objc private func stopVM() { actions.stopVM() }
    @objc private func useContext() { actions.useDockerContext() }
    @objc private func openConsoleLog() { actions.openConsoleLog() }
    @objc private func openDataFolder() { actions.openDataFolder() }
    @objc private func quit() { actions.quit() }
}

extension StatusMenuController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }
}
