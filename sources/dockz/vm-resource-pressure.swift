import Foundation

// Tells the user that a VM is about to run out of memory or disk, before it
// hangs. Observed 2026-12-26: test containers used up the Docker VM (2.8 GiB
// memory without swap, 24 GB disk), dockerd stopped answering, and the first
// thing DockZ said was that it had restarted the VM. This file decides, with
// no I/O. vm-resource-watch.swift asks the guests.

enum VMResource: String, CaseIterable {
    case memory, disk

    var label: String { self == .memory ? "memory" : "disk space" }

    /// Low when less than a tenth is left. Set by hand, 2026-12-27, from one
    /// VM: idle it had 68% of its memory and 17% of its disk available. The
    /// cap keeps a large disk quiet while many gigabytes are left.
    func lowKiB(ofTotal total: UInt64) -> UInt64 {
        switch self {
        case .memory: return total / 10
        case .disk: return min(total / 10, 5 * 1024 * 1024)
        }
    }

    /// Enough again: well above the low mark, so that a value moving around
    /// it does not warn over and over.
    func recoveredKiB(ofTotal total: UInt64) -> UInt64 { lowKiB(ofTotal: total) / 2 * 3 }

    /// Memory jumps (a build, a starting database), a disk that is almost
    /// full stays so.
    var lowReadingsNeeded: Int { self == .memory ? 2 : 1 }
}

/// What one guest has left. A resource it did not report is missing here:
/// not known is neither low nor fine.
struct VMResourceReading: Equatable {
    struct Amount: Equatable {
        var availableKiB: UInt64
        var totalKiB: UInt64

        var text: String {
            "\(DiskUsage.format(availableKiB * 1024)) of \(DiskUsage.format(totalKiB * 1024)) left"
        }
    }

    var amounts: [VMResource: Amount] = [:]
    var uptimeSeconds: Double = 0

    init(_ snapshot: MonitorParse.GuestSnapshot) {
        uptimeSeconds = snapshot.uptimeSeconds
        // A guest that answers has some memory left: 0 is a missing line.
        if snapshot.memTotalKiB > 0, snapshot.memAvailableKiB > 0 {
            amounts[.memory] = .init(availableKiB: snapshot.memAvailableKiB, totalKiB: snapshot.memTotalKiB)
        }
        // Here 0 is real, the line as a whole is there or not.
        if snapshot.diskSizeKiB > 0, let available = snapshot.diskAvailableKiB {
            amounts[.disk] = .init(availableKiB: available, totalKiB: snapshot.diskSizeKiB)
        }
    }

    var text: String {
        VMResource.allCases.compactMap { resource in
            amounts[resource].map { "\(resource.label) \($0.text)" }
        }.joined(separator: ", ")
    }
}

/// Follows the readings of one VM.
struct VMResourceTracker {
    enum Change: Equatable {
        case low(VMResource), recovered(VMResource)
    }

    /// What is low, with the amount last reported for it: a guest in trouble
    /// may answer only in part, and its warning must not go then.
    private(set) var low: [VMResource: VMResourceReading.Amount] = [:]
    private(set) var last: VMResourceReading?
    private var uptimeSeconds: Double = 0
    private var lowReadings: [VMResource: Int] = [:]

    /// Only for readings that arrived. A guest that does not answer changes
    /// nothing: one that hangs because it is full must keep its warning.
    mutating func record(_ reading: VMResourceReading) -> [Change] {
        // The uptime went back: another boot, nothing from before counts.
        // 0 is a missing line.
        if reading.uptimeSeconds > 0 {
            if reading.uptimeSeconds < uptimeSeconds { self = .init() }
            uptimeSeconds = reading.uptimeSeconds
        }
        last = reading
        var changes: [Change] = []
        for resource in VMResource.allCases {
            guard let amount = reading.amounts[resource] else { continue }
            if low[resource] != nil { low[resource] = amount }
            if amount.availableKiB < resource.lowKiB(ofTotal: amount.totalKiB) {
                lowReadings[resource, default: 0] += 1
                if lowReadings[resource, default: 0] >= resource.lowReadingsNeeded, low[resource] == nil {
                    low[resource] = amount
                    changes.append(.low(resource))
                }
            } else {
                lowReadings[resource] = 0
                if amount.availableKiB >= resource.recoveredKiB(ofTotal: amount.totalKiB), low.removeValue(forKey: resource) != nil {
                    changes.append(.recovered(resource))
                }
            }
        }
        return changes
    }
}

/// One warning as the user sees it.
struct VMResourceWarning: Equatable, Identifiable {
    let vmName: String
    /// The Docker VM has its limits in Settings, a machine got them for good
    /// when it was created.
    let isDockerVM: Bool
    let resource: VMResource
    let amount: VMResourceReading.Amount

    var id: String { "\(vmName)/\(resource.rawValue)" }

    var title: String {
        "\(vmName.prefix(1).uppercased())\(vmName.dropFirst()) is low on \(resource.label)"
    }

    var advice: String {
        switch (resource, isDockerVM) {
        case (.memory, true): return "Stop containers you do not need, or raise Memory in Settings."
        case (.disk, true): return "Clean up in Monitor, or raise the disk limit in Settings."
        case (.memory, false): return "Stop something that runs in it."
        case (.disk, false): return "Delete files in it."
        }
    }

    var body: String { "\(amount.text). When it runs out, the VM can hang. \(advice)" }
}
