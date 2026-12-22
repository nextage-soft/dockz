import CryptoKit
import Foundation

/// DockZ's own new versions: told once, never while turned off, and only
/// ever leading to DockZ's own release page.
extension TestRunner {
    static func appUpdates() {
        MainActor.assumeIsolated {
            let defaults = DefaultsInMemory()
            var latest: Result<String, Error> = .success("1.2.0")
            var asked = 0, told: [String] = []
            @MainActor func store(_ installed: String) -> AppUpdateStore {
                let store = AppUpdateStore(installed: installed, defaults: defaults) { asked += 1; return try latest.get() }
                store.notify = { title, _ in told.append(title) }
                return store
            }
            @MainActor func check(_ store: AppUpdateStore) {
                store.checkNow()
                expect(spin { !store.checking }, "app update: a check ends")
            }

            let first = store("1.1.0")
            check(first)
            expect(first.offered == "1.2.0" && told == ["DockZ 1.2.0 is available"], "app update: a newer release is told")
            check(first)
            let reopened = store("1.1.0")
            expectEqual(reopened.offered, "1.2.0", "app update: known again after a restart, before any answer")
            check(reopened)
            expectEqual(told.count, 1, "app update: told once per version, across restarts")

            let updated = store("1.2.0")
            expect(updated.offered == nil, "app update: nothing left to offer once updated")
            check(updated)
            expectEqual(updated.message, "You have the latest version.", "app update: Check Now says so")

            latest = .failure(ExtensionCatalogError.unreadableIndex("GitHub"))
            check(first)
            expect(first.message?.contains("GitHub") == true && first.offered == "1.2.0",
                   "app update: a failed check says why and forgets nothing")

            latest = .success("1.3.0")
            first.setEnabled(false)
            let before = asked
            let off = store("1.1.0")
            off.start()
            _ = spin(0.2)
            expect(!off.enabled && asked == before && off.offered == nil, "app update: turned off, nothing is asked or offered")
            check(off)
            expect(off.available == "1.3.0" && off.offered == nil && told.count == 1,
                   "app update: Check Now still answers, without a notification")
            off.setEnabled(true)
            expect(spin { told.count == 2 }, "app update: turned on again, asks at once and tells")

            let development = store("—")
            check(development)
            expect(development.offered == nil && told.count == 2, "app update: a build without a version is left alone")

            installingUpdates()

            func parse(_ json: String) -> String? { try? AppUpdateStore.parseLatest(Data(json.utf8)) }
            expectEqual(parse(#"{"tag_name":"v0.3.1","html_url":"https://evil.example"}"#), "0.3.1", "app update: tag read")
            for bad in [#"{"tag_name":"v1/../../x"}"#, #"{"tag_name":""}"#, #"{"message":"rate limited"}"#, "<html>"] {
                expect(parse(bad) == nil, "app update: refused \(bad)")
            }
            expectEqual(AppUpdateStore.releasePage("0.3.1")?.absoluteString,
                        "https://github.com/nextage-soft/dockz/releases/tag/v0.3.1", "app update: DockZ's own page")
        }
    }

    /// Asked first, never while something would be cut short, and a failure
    /// is told and leaves nothing behind. The swap itself is tried for real
    /// by `app-update-live`.
    @MainActor private static func installingUpdates() {
        let defaults = DefaultsInMemory()
        let store = AppUpdateStore(installed: "1.1.0", defaults: defaults) { "1.2.0" }
        var obstacle: String?, busy: String?, agrees = false, failure: Error?
        var asked = 0, quits = 0, discards = 0, pages: [String] = [], told: [String] = []
        nonisolated(unsafe) var prepared: [String] = []
        nonisolated(unsafe) var onPrepare: () -> Void = {}
        store.installer = .init(
            obstacle: { obstacle }, busy: { busy }, confirm: { _ in asked += 1; return agrees },
            prepare: { version, progress in
                prepared.append(version)
                progress(0.5)
                onPrepare()
                if let failure { throw failure }
            },
            quit: { quits += 1 }, discard: { discards += 1 }, openPage: { pages.append($0.lastPathComponent) },
            tell: { told.append("\($0): \($1)") })
        store.update()
        expect(asked == 0, "app install: nothing to do without a newer version")
        store.checkNow()
        expect(spin { !store.checking }, "app install: a newer version found")

        store.update()
        expect(asked == 1 && prepared.isEmpty && store.progress == nil, "app install: nothing happens when the user says no")
        agrees = true
        obstacle = "not writable"
        store.update()
        expect(pages == ["v1.2.0"] && asked == 1 && !store.canInstall, "app install: the release page where DockZ cannot replace itself")
        obstacle = nil
        busy = "The disk is being shrunk."
        store.update()
        expect(asked == 1 && store.message == busy && told.last?.hasSuffix(busy!) == true, "app install: refused, with the reason, during other work")
        busy = nil

        failure = AppUpdatePackage.Failure.badSignature
        store.update()
        store.update()
        expect(spin { store.progress == nil }, "app install: a failed download ends")
        expect(prepared == ["1.2.0"] && quits == 0 && store.message?.contains("not signed") == true
            && told.count == 2 && told.last?.contains("not signed") == true,
               "app install: a failure is told, DockZ stays open, a second press starts nothing")
        failure = nil

        onPrepare = { DispatchQueue.main.sync { busy = "Started meanwhile." } }
        store.update()
        expect(spin { store.progress == nil } && quits == 0 && discards == 1 && store.message == "Started meanwhile.",
               "app install: work begun during the download is not cut short")
        onPrepare = {}
        busy = nil

        store.update()
        expect(spin { quits == 1 } && store.prepared == "1.2.0", "app install: quits once ready")
        store.quitCancelled()
        expect(store.prepared == nil && discards == 2 && store.message?.contains("cancelled") == true,
               "app install: a cancelled quit is not an update waiting for the next one")
        store.quitCancelled()
        expectEqual(discards, 2, "app install: other cancelled quits mean nothing")

        store.undone("1.2.0")
        expect(store.record?.failed == "1.2.0" && told.last?.contains("1.1.0 was put back") == true && store.available == "1.2.0",
               "app install: a version put back is told, and can be tried again")

        // Signatures.
        let key = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
        let keys = [key, other].map { $0.publicKey.rawRepresentation.base64EncodedString() }
        let digest = String(repeating: "ab", count: 32)
        let signature = (try? AppUpdateSignature.sign(version: "1.2.0", sha256: digest, with: key)) ?? ""
        func valid(_ text: String, _ version: String = "1.2.0", _ sha: String = digest, _ keys: [String]) -> Bool {
            AppUpdateSignature.isValid(text, version: version, sha256: sha, keys: keys)
        }
        expect(valid(signature + "\n", "1.2.0", digest.uppercased(), [keys[0]]) && valid(signature, "1.2.0", digest, keys.reversed()),
               "app signature: accepted from any trusted key")
        expect(!valid(signature, "1.2.0", digest, [keys[1]]) && !valid(signature, "1.2.1", digest, keys)
            && !valid(signature, "1.2.0", String(repeating: "cd", count: 32), keys) && !valid(signature, "1.2.0", digest, [])
            && !valid("", "1.2.0", digest, keys) && !valid("bm9wZQ==", "1.2.0", digest, keys + ["bad"]),
               "app signature: refused for another key, version, file, or none")
        expect(AppUpdateSignature.publicKeys.allSatisfy { Data(base64Encoded: $0)?.count == 32 }, "app signature: built-in keys are keys")
        expectEqual(AppUpdatePackage.assetURL("0.4.0", signature: true)?.absoluteString,
                    "https://github.com/nextage-soft/dockz/releases/download/v0.4.0/DockZ-0.4.0.dmg.sig", "app package: DockZ's own files")
        expect(AppUpdatePackage.assetURL("../x") == nil, "app package: no other path")

        // Where an app is.
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("dockz-app-package-\(UUID().uuidString)")
        defer { try? files.removeItem(at: folder) }
        let app = folder.appendingPathComponent("DockZ.app")
        try? files.createDirectory(at: app, withIntermediateDirectories: true)
        let translocated = folder.appendingPathComponent("AppTranslocation/x/DockZ.app")
        try? files.createDirectory(at: translocated, withIntermediateDirectories: true)
        func package(_ url: URL) -> AppUpdatePackage { .init(app: url, bundleID: "x", installedVersion: "1.2.0", keys: keys) }
        expect(package(app).obstacle() == nil, "app package: a writable app can be replaced")
        expect(package(folder).obstacle() != nil && package(translocated).obstacle() != nil
            && package(URL(fileURLWithPath: "/System/Applications/Calculator.app")).obstacle() != nil,
               "app package: not a bare program, a translocated copy or a protected app")

        // What a launch finds.
        func leave(_ version: String?, undone: String? = nil) {
            let contents = package(app).staged.appendingPathComponent("Contents")
            try? files.createDirectory(at: contents, withIntermediateDirectories: true)
            if let version { NSDictionary(dictionary: ["CFBundleShortVersionString": version]).write(to: contents.appendingPathComponent("Info.plist"), atomically: true) }
            if let undone { try? Data("\(undone)\n".utf8).write(to: package(app).workFolder.appendingPathComponent("undone")) }
        }
        func gone() -> Bool { !files.fileExists(atPath: package(app).workFolder.path) }
        expect(package(app).finish() == .none, "app launch: usually nothing")
        leave("1.3.0")
        expect(package(app).finish() == .none && gone(), "app launch: a version prepared but never used is deleted")
        leave(nil)
        expect(package(app).finish() == .none && gone(), "app launch: an unfinished copy is deleted")
        leave("1.3.0", undone: "1.3.0")
        expect(package(app).finish() == .undone("1.3.0") && gone(), "app launch: told that a version was put back")
        try? files.createDirectory(at: package(app).workFolder, withIntermediateDirectories: true)
        try? Data("1.3.0\nmacOS said no.\nReally.".utf8).write(to: package(app).workFolder.appendingPathComponent("refused"))
        expect(package(app).finish() == .refused("1.3.0", "macOS said no.\nReally.") && gone(), "app launch: told why a version is not in place")
        leave("1.1.0")
        expect(package(app).finish() == .updated && files.fileExists(atPath: package(app).workFolder.appendingPathComponent("started").path),
               "app launch: the new version says it runs")
    }
}

/// Nothing on disk: even an emptied suite leaves a file in ~/Library/Preferences.
private final class DefaultsInMemory: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}
