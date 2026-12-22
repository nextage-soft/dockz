import AppKit

/// Connects updating to the running app: the question, the quit, the swap.
extension AppDelegate {
    var updatePackage: AppUpdatePackage {
        AppUpdatePackage(app: Bundle.main.bundleURL, bundleID: Bundle.main.bundleIdentifier ?? "",
                         installedVersion: AppInfo.version)
    }

    func startAppUpdates(_ updates: AppUpdateStore, busy: @escaping () -> String?) {
        let package = updatePackage
        updates.installer = .init(
            obstacle: {
                AppUpdateSignature.publicKeys.isEmpty ? "this build cannot check releases" : package.obstacle()
            },
            busy: busy,
            confirm: Self.confirmUpdate,
            prepare: { try package.prepare($0, progress: $1) },
            // Not from here: this runs in a main queue block, and shutting the
            // VMs down waits for other blocks of that queue.
            quit: { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) },
            discard: { package.discard() },
            openPage: { NSWorkspace.shared.open($0) },
            tell: { [weak updates] title, why in Self.tell(title, why, updates) })
        switch updateOutcome {
        case .none: break
        case .updated: HostLog.write("update: now DockZ \(AppInfo.versionLong)")
        case .undone(let version): updates.undone(version)
        case .refused(let version, let why): updates.notInstalled(version, why)
        }
        updates.start()
    }

    /// The last moment: the VMs are down and nothing can stop the quit now.
    func installPreparedUpdate(_ updates: AppUpdateStore) {
        guard let version = updates.prepared else { return }
        do {
            try updatePackage.swapAndReopen(version: version)
            HostLog.write("update: DockZ \(version) in place, opening it")
        } catch {
            HostLog.write("update: DockZ \(version) not installed: \(error.localizedDescription)")
        }
    }

    /// Later and outside the main queue, which stands still while an alert
    /// shown from one of its blocks is open (the VM may be starting).
    static func outsideMainQueue(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform { MainActor.assumeIsolated(work) }
    }

    private static func tell(_ title: String, _ why: String, _ updates: AppUpdateStore?) {
        outsideMainQueue { [weak updates] in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = why
            alert.addButton(withTitle: "OK")
            if updates?.available != nil { alert.addButton(withTitle: "Open Release Page") }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn { updates?.openReleasePage() }
        }
    }

    private static func confirmUpdate(_ version: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Update DockZ to \(version)?"
        alert.informativeText = """
        DockZ downloads the new version, then quits and opens it. \
        All containers and Linux machines stop while it does. Containers with a restart policy start again with Docker, \
        others and Linux machines stay stopped until you start them.

        If the new version does not start, this one is put back.
        """
        alert.addButton(withTitle: "Update & Restart")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
