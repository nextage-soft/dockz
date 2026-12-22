import CryptoKit
import Foundation

/// Downloads a file and checks it against a SHA-256 before anyone uses it.
/// Shared by everything DockZ fetches from a publisher: the managed docker CLI
/// (digests pinned in the app) and extensions (digests the publisher lists
/// next to each release). A file that fails the check is deleted, never kept.
enum VerifiedDownload {
    enum Failure: LocalizedError, Equatable {
        case downloadFailed(String)
        case digestMismatch(String)

        var errorDescription: String? {
            switch self {
            case .downloadFailed(let what): return "Could not download \(what)."
            case .digestMismatch(let what):
                return "\(what) failed its checksum check and was discarded. Nothing was installed."
            }
        }
    }

    /// Blocking: call it off the main thread. Downloads `url` to `destination`
    /// (replacing what is there) and returns once the digest matches.
    /// `progress` gets the fraction done, from URLSession's own queue.
    static func fetch(_ url: URL, sha256 expected: String, named what: String,
                      to destination: URL, progress: ((Double) -> Void)? = nil) throws {
        try fetch(url, named: what, to: destination, progress: progress)
        try verify(destination, sha256: expected, named: what)
    }

    /// Without the check: for a file whose digest is checked by other means
    /// (a DockZ release is checked against its signature).
    static func fetch(_ url: URL, named what: String, to destination: URL, progress: ((Double) -> Void)? = nil) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var failure: Error?
        let task = URLSession.shared.downloadTask(with: url) { temporary, response, error in
            defer { semaphore.signal() }
            if let error { failure = error; return }
            guard let temporary,
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                failure = Failure.downloadFailed(what)
                return
            }
            // The temp file vanishes when this handler returns: move it first.
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: temporary, to: destination)
            } catch {
                failure = error
            }
        }
        let observation = progress.map { report in
            task.progress.observe(\.fractionCompleted) { value, _ in report(value.fractionCompleted) }
        }
        task.resume()
        semaphore.wait()
        observation?.invalidate()

        if let failure { throw failure }
    }

    /// Keeps `file` only when its digest matches, deletes it otherwise.
    static func verify(_ file: URL, sha256 expected: String, named what: String) throws {
        guard try sha256(of: file) == expected.lowercased() else {
            try? FileManager.default.removeItem(at: file)
            throw Failure.digestMismatch(what)
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A SHA-256 as publishers write it: 64 hex digits, any case.
    static func isSHA256(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy(\.isHexDigit)
    }
}
