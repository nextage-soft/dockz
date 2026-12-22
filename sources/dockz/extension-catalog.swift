import Foundation

/// What DockZ knows about each extension it can install: where the latest
/// release lives, which programs to keep from it, and how its guest service
/// runs. Nothing here is bundled with the app. The programs are downloaded
/// only when the user turns an extension on (user's rule: no third-party
/// code in DockZ unless they choose it, because of CVE churn).
///
/// Versions are always the publisher's latest, checked against the SHA-256
/// the publisher lists for that release. A release without a published
/// checksum is refused. Pinning versions in DockZ was the alternative, but
/// then a security fix would wait for a DockZ release (decided 2026-12-21).
struct ExtensionDefinition: Identifiable {
    /// Lowercase id, also the guest folder and service instance name.
    let id: String
    let name: String
    let summary: String
    /// SF Symbol for the card.
    let symbol: String
    /// Program names kept from the artifact, e.g. tailscale, tailscaled.
    let programs: [String]
    /// The guest service, or nil when the extension runs nothing until set up.
    let service: ExtensionServiceSpec?
    /// The compose label that joins a container: `<label>=join`. Named after
    /// what the user knows the extension as, not after its program.
    let label: String
    /// How to ask it whether it works, for updates.
    var health: ExtensionHealthSpec?
    /// How it shares containers, nil when it does not.
    var share: ExtensionShareSpec?
    /// Blocking: asks the publisher for the latest release. Off the main thread.
    let resolveLatest: () throws -> ExtensionRelease
}

/// How the generic guest service (/etc/init.d/dockz-ext) runs an extension.
/// Written to service.conf, so changing it needs no new init script.
struct ExtensionServiceSpec: Equatable {
    /// Program from the current version folder.
    let command: String
    let arguments: [String]
    /// Kernel modules loaded before start, e.g. tun.
    let modules: [String]
    /// A network interface the extension adds, fenced off by the guest
    /// (dockz-ext-fence) so only joined containers get through it.
    var fence: String? = nil
    /// A file the host writes once the user has set the extension up (a
    /// secret, kept on tmpfs). Until it exists the service is not started,
    /// and it never joins the boot runlevel: after a boot the host writes
    /// the file again and starts the service.
    var requires: String? = nil
}

struct ExtensionRelease: Equatable {
    enum Format: String { case tgz, binary }

    let version: String
    let url: URL
    let sha256: String
    let format: Format
}

enum ExtensionCatalogError: LocalizedError, Equatable {
    case unreadableIndex(String)
    case noChecksum(String)
    case badVersion(String)

    var errorDescription: String? {
        switch self {
        case .unreadableIndex(let publisher):
            return "Could not read the latest release from \(publisher)."
        case .noChecksum(let publisher):
            return "\(publisher) did not publish a checksum for this release, so it was not installed."
        case .badVersion(let version):
            return "The release version \"\(version)\" is not one DockZ can install."
        }
    }
}

enum ExtensionCatalog {
    /// Guest folder of every extension: /var/lib/dockz/extensions/<id>.
    static let guestRoot = "/var/lib/dockz/extensions"

    static let all: [ExtensionDefinition] = [tailscale, cloudflared]

    static func definition(_ id: String) -> ExtensionDefinition? {
        all.first { $0.id == id }
    }

    // MARK: - Tailscale

    static let tailscale = ExtensionDefinition(
        id: "tailscale",
        name: "Tailscale",
        summary: "Share containers with your team in your tailnet. Nothing is public.",
        symbol: "point.3.connected.trianglepath.dotted",
        programs: ["tailscale", "tailscaled"],
        // Kernel networking (tailscale0): joined containers reach the tailnet
        // through the VM's routing, which userspace networking cannot do.
        // Until the user signs in it adds no route or firewall rule.
        service: ExtensionServiceSpec(
            command: "tailscaled",
            arguments: ["--state=\(guestRoot)/tailscale/state/tailscaled.state",
                        "--socket=\(TailscaleExtension.socket)",
                        "--tun=\(TailscaleExtension.interface)"],
            modules: ["tun"],
            fence: TailscaleExtension.interface),
        label: "dockz.tailscale",
        health: TailscaleExtension.health,
        share: ExtensionShareSpec(
            reach: .privateNetwork, symbol: "point.3.connected.trianglepath.dotted",
            sharedSymbol: "point.3.filled.connected.trianglepath.dotted",
            offer: "Share in your tailnet", shared: "Shared in your tailnet",
            toggle: "Share in my tailnet (Tailscale)", linkTitle: "Team link"),
        resolveLatest: {
            let index = try fetch(URL(string: "https://pkgs.tailscale.com/stable/?mode=json")!,
                                  publisher: "Tailscale")
            let (version, tarball) = try parseTailscaleIndex(index)
            let url = URL(string: "https://pkgs.tailscale.com/stable/\(tarball)")!
            let checksum = try fetch(url.appendingPathExtension("sha256"), publisher: "Tailscale")
            guard let sha256 = parseChecksumFile(checksum) else {
                throw ExtensionCatalogError.noChecksum("Tailscale")
            }
            return ExtensionRelease(version: version, url: url, sha256: sha256, format: .tgz)
        })

    /// pkgs.tailscale.com/stable/?mode=json: TarballsVersion plus a
    /// Tarballs map from architecture to file name (arm64 for the VM).
    static func parseTailscaleIndex(_ data: Data) throws -> (version: String, tarball: String) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["TarballsVersion"] as? String,
              let tarball = (json["Tarballs"] as? [String: Any])?["arm64"] as? String,
              !tarball.contains("/"), !tarball.hasPrefix(".")
        else { throw ExtensionCatalogError.unreadableIndex("Tailscale") }
        guard isInstallableVersion(version) else { throw ExtensionCatalogError.badVersion(version) }
        return (version, tarball)
    }

    // MARK: - Cloudflare Tunnel

    static let cloudflaredAsset = "cloudflared-linux-arm64"

    static let cloudflared = ExtensionDefinition(
        id: "cloudflared",
        name: "Cloudflare Tunnel",
        summary: "Make a container public on the internet through Cloudflare.",
        symbol: "cloud",
        programs: ["cloudflared"],
        // Runs once the user signed in to Cloudflare (Account mode): the
        // tunnel token is the only thing it needs, its routes live at
        // Cloudflare. Quick mode runs its own processes, not this service.
        // --no-autoupdate: updates go through DockZ, never a self-replace in
        // versions/. The fixed metrics address answers /ready.
        service: ExtensionServiceSpec(
            command: "cloudflared",
            arguments: ["tunnel", "--no-autoupdate", "--metrics", CloudflareExtension.metrics,
                        "run", "--token-file", CloudflareExtension.tokenFile],
            modules: [],
            requires: CloudflareExtension.tokenFile),
        label: "dockz.cloudflare",
        health: CloudflareExtension.health,
        share: ExtensionShareSpec(
            reach: .internet, symbol: "globe", sharedSymbol: "globe.badge.chevron.backward",
            offer: "Make public on the internet", shared: "Public on the internet",
            toggle: "Public on the internet (Cloudflare)", linkTitle: "Public link"),
        resolveLatest: {
            let latest = try fetch(
                URL(string: "https://api.github.com/repos/cloudflare/cloudflared/releases/latest")!,
                publisher: "Cloudflare")
            return try parseGitHubRelease(latest, asset: cloudflaredAsset, publisher: "Cloudflare")
        })

    /// GitHub's latest-release JSON: tag_name, and per asset its download
    /// URL and a "sha256:<hex>" digest that GitHub computes on upload.
    static func parseGitHubRelease(_ data: Data, asset name: String, publisher: String) throws -> ExtensionRelease {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let asset = (json["assets"] as? [[String: Any]])?.first(where: { $0["name"] as? String == name }),
              let link = asset["browser_download_url"] as? String, let url = URL(string: link),
              url.scheme == "https"
        else { throw ExtensionCatalogError.unreadableIndex(publisher) }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isInstallableVersion(version) else { throw ExtensionCatalogError.badVersion(version) }
        guard let digest = asset["digest"] as? String, digest.hasPrefix("sha256:"),
              VerifiedDownload.isSHA256(String(digest.dropFirst("sha256:".count)))
        else { throw ExtensionCatalogError.noChecksum(publisher) }
        return ExtensionRelease(version: version, url: url,
                                sha256: String(digest.dropFirst("sha256:".count)).lowercased(),
                                format: .binary)
    }

    // MARK: - Shared

    /// The version becomes a guest folder name: the guest receiver allows
    /// only these characters and no leading dot, so the host checks the same.
    static func isInstallableVersion(_ version: String) -> Bool {
        guard let first = version.first, first != "." else { return false }
        return version.count <= 64 && version.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-")
        }
    }

    /// A `.sha256` file: the digest, optionally followed by a file name.
    static func parseChecksumFile(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              let first = text.split(whereSeparator: { $0 == " " || $0.isNewline }).first,
              VerifiedDownload.isSHA256(String(first))
        else { return nil }
        return first.lowercased()
    }

    /// Blocking GET for small index files.
    private static func fetch(_ url: URL, publisher: String) throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("DockZ", forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        var result: Data?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { result = data }
            semaphore.signal()
        }.resume()
        semaphore.wait()
        guard let result else { throw ExtensionCatalogError.unreadableIndex(publisher) }
        return result
    }
}
