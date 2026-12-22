import Foundation

/// Extensions live in the local VM, so what is known about them ends with
/// it. The choices the user saved (joins, names, sign-in ids) stay.
extension ExtensionStore {
    /// The local engine became usable or stopped being so (pushed by
    /// DashboardStore.localEngineChanged, whatever engine is shown).
    func engineChanged(available: Bool) {
        session += 1
        vmReachable = available
        // What they say about the VM's next start has come or gone.
        notices = [:]
        if available {
            housekeep()
            return refresh()
        }
        // An install or removal under way ends by itself, with an error.
        phases = phases.filter { $0.value.isWorking }
        localContainers = []
        pendingJoins = [:]
        tailscale.engineStopped()
        if cloudflare.signingIn {
            stopCloudflareSignIn(message: "The VM stopped before the sign-in finished. Sign in again.")
        }
        cloudflare.engineStopped()
    }

    /// Every change the user makes to an extension starts here: with the VM
    /// down it could not be applied (or undone at Cloudflare), so it is
    /// refused with the reason instead of being half done.
    func allowChange() -> Bool {
        if vmReachable { return true }
        reportRefusal()
        return false
    }

    /// `allowChange` for a change that runs in the guest.
    func shellForChange() -> DockerAPIClient.VsockConnect? {
        guard allowChange() else { return nil }
        if let connect = shellProvider() { return connect }
        reportRefusal()
        return nil
    }
}
