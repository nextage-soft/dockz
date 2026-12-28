import Foundation

/// A VM about to run out of memory or disk (vm-resource-pressure.swift and
/// vm-resource-watch.swift).
extension TestRunner {
    private static let gib: UInt64 = 1024 * 1024

    private static func snapshot(memoryKiB: UInt64 = 2 * gib, diskKiB: UInt64? = 10 * gib,
                                 uptime: Double = 100) -> MonitorParse.GuestSnapshot {
        var snapshot = MonitorParse.GuestSnapshot(busyJiffies: 1, totalJiffies: 2, memTotalKiB: 4 * gib,
                                                  memAvailableKiB: memoryKiB, cachedKiB: 0, load1: 0,
                                                  uptimeSeconds: uptime, diskUsedKiB: 0,
                                                  diskSizeKiB: diskKiB == nil ? 0 : 24 * gib)
        snapshot.diskAvailableKiB = diskKiB
        return snapshot
    }

    static func vmResources() {
        vmResourceReadings()
        vmResourceTracking()
        MainActor.assumeIsolated { vmResourceWatching() }
    }

    private static func vmResourceReadings() {
        // As the Docker VM answered on 2026-12-27.
        let memory = "cpu 10 0 10 100 0 0 0\nMemTotal: 2982056 kB\nMemAvailable: 2029544 kB\n"
        let disk = "UPTIME 26820.11\nDISK /dev/vda2 24397160 19140684 4071752 82% /\n"
        guard let whole = MonitorParse.guestSnapshot(from: memory + disk),
              let noDisk = MonitorParse.guestSnapshot(from: memory),
              let noAvailable = MonitorParse.guestSnapshot(from: "cpu 10 0 10 100 0 0 0\nMemTotal: 2982056 kB\n" + disk) else {
            return expect(false, "resources: guest output parsed")
        }
        expectEqual(whole.diskAvailableKiB, 4071752, "resources: df's Available, not size − used")
        var tracker = VMResourceTracker()
        _ = tracker.record(.init(whole))
        expectEqual(tracker.record(.init(whole)), [], "resources: a normal VM is not low")
        expectEqual(Set(VMResourceReading(noDisk).amounts.keys), [.memory], "resources: no df line → disk unknown, not full")
        expectEqual(Set(VMResourceReading(noAvailable).amounts.keys), [.disk], "resources: no MemAvailable → memory unknown, not used up")
        expectEqual(VMResourceReading(snapshot(diskKiB: 0)).amounts[.disk]?.availableKiB, 0, "resources: a full disk is a reading")
        expectEqual(VMResource.disk.lowKiB(ofTotal: 500 * gib), 5 * gib, "resources: the disk mark is capped")
    }

    private static func vmResourceTracking() {
        var memory = VMResourceTracker()
        expectEqual(memory.record(.init(snapshot(memoryKiB: gib / 10))), [], "resources: one low memory reading is not enough")
        expectEqual(memory.record(.init(snapshot())), [], "resources: a jump of memory says nothing")
        _ = memory.record(.init(snapshot(memoryKiB: gib / 10)))
        expectEqual(memory.record(.init(snapshot(memoryKiB: gib / 10))), [.low(.memory)], "resources: two in a row warn")
        expectEqual(memory.record(.init(snapshot(memoryKiB: gib / 10))), [], "resources: warned once")
        expectEqual(memory.record(.init(snapshot(memoryKiB: gib / 2))), [], "resources: just above the mark is still low")
        expectEqual(memory.record(.init(snapshot(memoryKiB: gib))), [.recovered(.memory)], "resources: well above it is not")

        var disk = VMResourceTracker()
        expectEqual(disk.record(.init(snapshot(diskKiB: gib))), [.low(.disk)], "resources: one low disk reading warns")
        expectEqual(disk.record(.init(snapshot(diskKiB: nil))), [], "resources: a missing df line clears nothing")
        expect(disk.low[.disk]?.availableKiB == gib, "resources: still low after a missing line")
        expectEqual(disk.record(.init(snapshot(diskKiB: gib, uptime: 5))), [.low(.disk)], "resources: another boot starts over")
    }

    @MainActor
    private static func vmResourceWatching() {
        var clock: TimeInterval = 1000
        var pending: [(name: String, answer: (MonitorParse.GuestSnapshot?) -> Void)] = []
        var told: [String] = []
        let watch = VMResourceWatch(ask: { pending.append(($0.name, $1)) }, now: { clock })
        watch.notify = { title, _ in told.append(title) }
        let docker = VMResourceWatch.Target(name: "Docker VM", isDockerVM: true, connect: { _, _ in })
        let machine = VMResourceWatch.Target(name: "machine web", isDockerVM: false, connect: { _, _ in })
        var running = [docker, machine]
        watch.start { running }
        func round(_ answers: [String: MonitorParse.GuestSnapshot]) {
            clock += VMResourceWatch.interval
            pending = []
            watch.check()
            pending.forEach { $0.answer(answers[$0.name]) }
        }

        round(["Docker VM": snapshot(diskKiB: gib), "machine web": snapshot()])
        expectEqual(told, ["Docker VM is low on disk space"], "watch: only the VM that is low")
        round(["machine web": snapshot(diskKiB: gib)])
        expectEqual(watch.warnings.map(\.id), ["Docker VM/disk", "machine web/disk"],
                    "watch: a VM that stops answering keeps its warning")
        expectEqual(told.last, "Machine web is low on disk space", "watch: machines are told about too")
        expect(watch.warnings.map(\.section) == [.settings, .machines], "watch: each leads to where it can be changed")
        expect(watch.lastReading(of: "Docker VM").hasSuffix("read 30 s before"), "watch: the log says how old the reading is")
        expect(watch.lowBeforeHang("Docker VM")?.contains("low on disk space") == true, "watch: the restart alert names it")

        // A guest in trouble may answer only in part.
        let toldBefore = told.count
        round(["Docker VM": snapshot(diskKiB: nil, uptime: 0)])
        expectEqual(watch.warnings.map(\.id), ["Docker VM/disk", "machine web/disk"],
                    "watch: an answer without the disk and uptime lines keeps the warning")
        expect(watch.lowBeforeHang("Docker VM")?.contains("low on disk space") == true,
               "watch: the restart alert still names it after such an answer")
        round(["Docker VM": snapshot(diskKiB: gib)])
        expectEqual(told.count, toldBefore, "watch: and it is not told about again")

        // A hanging guest is not asked again until the deadline.
        pending = []
        watch.check()
        let late = pending
        watch.check()
        expectEqual(pending.count, 2, "watch: one question at a time per VM")
        clock += VMResourceWatch.answerDeadline
        watch.check()
        expectEqual(pending.count, 4, "watch: asked again when no answer ever came")

        running = [machine]
        watch.forgetStopped()
        expectEqual(watch.warnings.map(\.vmName), ["machine web"], "watch: a warning goes with its VM")
        running = [docker, machine]
        watch.check()
        late.first { $0.name == "Docker VM" }?.answer(snapshot(diskKiB: 0))
        expectEqual(watch.warnings.map(\.vmName), ["machine web"], "watch: an answer from before the stop is dropped")
        expect(watch.lowBeforeHang("Docker VM") == nil, "watch: nothing to add when nothing was low")
        watch.stop()
    }
}
