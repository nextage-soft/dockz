import Foundation
import Security

/// Gets a release ready next to the installed app: downloaded, its signature
/// checked, its app checked and copied. Nothing here touches the running
/// app, so a failure at any point leaves everything as it was.
struct AppUpdatePackage {
    enum Failure: LocalizedError, Equatable {
        case notSigned(String)
        case badSignature
        case unusable(String)

        var errorDescription: String? {
            switch self {
            case .notSigned(let version): return "DockZ \(version) cannot be installed from here yet. Get it from its release page, or try again later."
            case .badSignature: return "The download is not signed by DockZ and was discarded. Nothing was installed."
            case .unusable(let why): return "The new version cannot be installed: \(why). Nothing was changed."
            }
        }
    }

    /// The app to replace.
    let app: URL
    let bundleID: String
    let installedVersion: String
    var keys = AppUpdateSignature.publicKeys

    /// Beside the app, because swapping needs the same volume. Hidden, and
    /// the copies in it have no .app suffix, so Spotlight and LaunchServices
    /// do not take them for installed apps.
    var workFolder: URL { app.deletingLastPathComponent().appendingPathComponent(".dockz-update") }
    var staged: URL { workFolder.appendingPathComponent("bundle") }

    /// Why this copy cannot replace itself, nil when it can.
    func obstacle() -> String? {
        guard app.pathExtension == "app" else { return "DockZ is not running from an app" }
        // macOS runs an app opened from the download folder from a read-only copy.
        guard !app.path.contains("/AppTranslocation/"),
              (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly != true else {
            return "DockZ is not in the Applications folder"
        }
        let files = FileManager.default
        guard files.isWritableFile(atPath: app.deletingLastPathComponent().path), files.isWritableFile(atPath: app.path) else {
            return "this account may not change \(app.path)"
        }
        return nil
    }

    static func assetURL(_ version: String, signature: Bool = false) -> URL? {
        guard ExtensionCatalog.isInstallableVersion(version) else { return nil }
        return URL(string: "\(AppInfo.homepage)/releases/download/v\(version)/DockZ-\(version).dmg\(signature ? ".sig" : "")")
    }

    /// Blocking: call it off the main thread.
    func prepare(_ version: String, progress: @escaping (Double) -> Void) throws {
        guard let image = Self.assetURL(version), let signatureURL = Self.assetURL(version, signature: true) else {
            throw Failure.unusable("\(version) is not a version")
        }
        // First, so an unsigned release costs no download.
        guard let signature = try? ExtensionCatalog.fetch(signatureURL, publisher: "GitHub") else {
            throw Failure.notSigned(version)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("DockZ.dmg")
        try VerifiedDownload.fetch(image, named: "DockZ \(version)", to: file, progress: progress)
        try stage(file, signature: String(decoding: signature, as: UTF8.self), version: version)
    }

    /// Checks a downloaded image and leaves its app in `staged`.
    func stage(_ image: URL, signature: String, version: String) throws {
        guard AppUpdateSignature.isValid(signature, version: version, sha256: try VerifiedDownload.sha256(of: image), keys: keys)
        else { throw Failure.badSignature }
        discard()
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-mount-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mount) }
        guard Self.hdiutil(["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, image.path]) else {
            throw Failure.unusable("its disk image does not open")
        }
        defer { if !Self.hdiutil(["detach", mount.path]) { _ = Self.hdiutil(["detach", "-force", mount.path]) } }
        do {
            try FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: mount.appendingPathComponent("DockZ.app"), to: staged)
            try check(staged, version: version)
        } catch {
            discard()
            throw error
        }
    }

    func discard() { try? FileManager.default.removeItem(at: workFolder) }

    /// The copy that will be used, not the one in the image.
    private func check(_ bundle: URL, version: String) throws {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist), info["CFBundleIdentifier"] as? String == bundleID else {
            throw Failure.unusable("it is a different app")
        }
        let found = info["CFBundleShortVersionString"] as? String ?? "?"
        guard found == version, UpdateRecord.isNewer(found, than: installedVersion) else {
            throw Failure.unusable("it contains version \(found)")
        }
        if let minimum = info["LSMinimumSystemVersion"] as? String {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            guard !UpdateRecord.isNewer(minimum, than: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") else {
                throw Failure.unusable("it needs macOS \(minimum)")
            }
        }
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw Failure.unusable("it is damaged")
        }
    }

    private static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
