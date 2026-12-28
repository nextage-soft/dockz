import Foundation

/// Bulk removal in two steps: `planRemoval` reads what would go and shows it,
/// `confirmRemoval` deletes that. Nothing in the app deletes several things
/// at once any other way.
extension DashboardStore {
    static let planningKey = "plan-removal"
    static let removingKey = "bulk-removal"

    var removalBusy: Bool { busyIDs.contains(Self.planningKey) || busyIDs.contains(Self.removingKey) }

    func planRemoval(_ kinds: Set<RemovalPlan.Kind>, danglingImagesOnly: Bool = false) {
        guard !removalBusy, let api = requireAPI() else { return }
        cleanupResult = ""
        busyIDs.insert(Self.planningKey)
        api.removalInventory(completion: fromThisEngine { store, inventory in
            store.busyIDs.remove(Self.planningKey)
            guard let inventory else {
                store.lastError = "Docker did not say what is unused. Nothing was removed."
                return
            }
            store.removalPlan = .make(kinds, danglingImagesOnly: danglingImagesOnly, from: inventory)
        })
    }

    /// Deletes what the shown plan lists. The plan goes away with its engine
    /// (see dropEngineData), so it is never carried out on another one.
    /// `reclaim` gives the freed space back to the Mac afterwards.
    func confirmRemoval(reclaim: Bool) {
        guard let plan = removalPlan, !plan.items.isEmpty, !removalBusy else { return }
        guard let api = requireAPI() else { return }
        removalPlan = nil
        // Where it runs, taken now: another environment may be shown when it ends.
        let local = environments.isLocal
        let place = environments.selected.map { "on \($0.name)" } ?? "inside the VM"
        let session = engineSession
        busyIDs.insert(Self.removingKey)
        api.carryOut(plan) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error = outcome.errorMessage { self.lastError = error }
                guard self.engineSession == session else { return }
                self.busyIDs.remove(Self.removingKey)
                self.refreshAll()
                // Only the local VM's sparse disk lives on this Mac. A remote
                // host's disk is its own.
                let reclaims = reclaim && local && outcome.removed > 0
                self.cleanupResult = "Removed \(outcome.removed) of \(plan.items.count). "
                    + "Docker reports \(DiskUsage.format(outcome.freedBytes)) of images and build cache freed \(place)"
                    + (reclaims ? ", reclaiming for your Mac…" : ".")
                if reclaims { self.reclaimDiskSpace() }
            }
        }
    }
}
