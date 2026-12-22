import Foundation

/// DockZ's own new versions: told once, never while turned off, and only
/// ever leading to DockZ's own release page.
extension TestRunner {
    static func appUpdates() {
        MainActor.assumeIsolated {
            let suite = "dockz-app-update-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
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

            func parse(_ json: String) -> String? { try? AppUpdateStore.parseLatest(Data(json.utf8)) }
            expectEqual(parse(#"{"tag_name":"v0.3.1","html_url":"https://evil.example"}"#), "0.3.1", "app update: tag read")
            for bad in [#"{"tag_name":"v1/../../x"}"#, #"{"tag_name":""}"#, #"{"message":"rate limited"}"#, "<html>"] {
                expect(parse(bad) == nil, "app update: refused \(bad)")
            }
            expectEqual(AppUpdateStore.releasePage("0.3.1")?.absoluteString,
                        "https://github.com/nextage-soft/dockz/releases/tag/v0.3.1", "app update: DockZ's own page")
        }
    }
}
