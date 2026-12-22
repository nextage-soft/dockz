import Foundation

/// Management calls used by the dashboard (containers / images / volumes).
extension DockerAPIClient {
    func requestData(method: String, path: String, completion: @escaping (Result<RawHTTPCall.Response, Error>) -> Void) {
        openStream { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let connection):
                RawHTTPCall(stream: connection).request(method: method, path: path, completion: completion)
            }
        }
    }

    /// Every list is nil when the engine did not answer, so no caller takes
    /// "no answer" for "nothing there": one that removes things for what is
    /// missing, or a page that would say "No containers yet".
    func listJSON(_ path: String, completion: @escaping ([[String: Any]]?) -> Void) {
        requestData(method: "GET", path: path) { result in
            guard case .success(let response) = result, response.status == 200,
                  let array = try? JSONSerialization.jsonObject(with: response.body) as? [[String: Any]] else {
                completion(nil)
                return
            }
            completion(array)
        }
    }

    // MARK: - Listing

    func listAllContainers(completion: @escaping ([ContainerSummary]?) -> Void) {
        listJSON("/containers/json?all=true") { completion($0?.compactMap(ContainerSummary.init)) }
    }

    func listImages(completion: @escaping ([ImageSummary]?) -> Void) {
        listJSON("/images/json") { completion($0?.compactMap(ImageSummary.init)) }
    }

    enum ImageLabelsAnswer: Equatable {
        case labels([String: String])
        /// The engine has no such image (any more).
        case gone
        case noAnswer
    }

    /// The labels an image itself carries.
    func imageLabels(id: String, completion: @escaping (ImageLabelsAnswer) -> Void) {
        requestData(method: "GET", path: "/images/\(id)/json") { result in
            guard case .success(let response) = result else { return completion(.noAnswer) }
            if response.status == 404 { return completion(.gone) }
            guard response.status == 200,
                  let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
            else { return completion(.noAnswer) }
            completion(.labels((object["Config"] as? [String: Any])?["Labels"] as? [String: String] ?? [:]))
        }
    }

    func listVolumes(completion: @escaping ([VolumeSummary]?) -> Void) {
        requestData(method: "GET", path: "/volumes") { result in
            guard case .success(let response) = result, response.status == 200,
                  let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
                completion(nil)
                return
            }
            // An engine without volumes answers with null.
            completion((object["Volumes"] as? [[String: Any]] ?? []).compactMap(VolumeSummary.init))
        }
    }

    // MARK: - Actions (completion: error message or nil on success)

    private func expectSuccess(method: String, path: String, completion: @escaping (String?) -> Void) {
        requestData(method: method, path: path) { result in
            switch result {
            case .failure(let error):
                completion(error.localizedDescription)
            case .success(let response) where response.status < 300:
                completion(nil)
            case .success(let response):
                let message = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["message"] as? String
                completion(message ?? "HTTP \(response.status)")
            }
        }
    }

    func containerAction(_ verb: String, id: String, completion: @escaping (String?) -> Void) {
        expectSuccess(method: "POST", path: "/containers/\(id)/\(verb)", completion: completion)
    }

    func removeContainer(id: String, completion: @escaping (String?) -> Void) {
        expectSuccess(method: "DELETE", path: "/containers/\(id)?force=true&v=false", completion: completion)
    }

    func removeImage(id: String, completion: @escaping (String?) -> Void) {
        expectSuccess(method: "DELETE", path: "/images/\(id)", completion: completion)
    }

    func pruneImages(completion: @escaping (String?) -> Void) {
        expectSuccess(method: "POST", path: "/images/prune", completion: completion)
    }

    func removeVolume(name: String, completion: @escaping (String?) -> Void) {
        expectSuccess(method: "DELETE", path: "/volumes/\(name)", completion: completion)
    }

    func pruneVolumes(completion: @escaping (String?) -> Void) {
        expectSuccess(method: "POST", path: "/volumes/prune", completion: completion)
    }

    // MARK: - Clean up (space-freeing prunes)

    /// Runs one prune endpoint. Docker answers `{"…Deleted": […], "SpaceReclaimed": n}`;
    /// the byte count is surfaced so the cleanup panel can total what was freed.
    func prune(_ path: String, completion: @escaping (_ error: String?, _ reclaimedBytes: UInt64) -> Void) {
        postJSON(path: path, json: nil) { result in
            switch result {
            case .failure(let error):
                completion(error.localizedDescription, 0)
            case .success(let response) where (200..<300).contains(response.status):
                completion(nil, Self.spaceReclaimed(response.body))
            case .success(let response):
                let message = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["message"] as? String
                completion(message ?? "HTTP \(response.status)", 0)
            }
        }
    }

    /// `SpaceReclaimed` from a prune response; NSNumber bridges docker's
    /// integer-or-float JSON number. Missing field (networks/prune) → 0.
    static func spaceReclaimed(_ body: Data) -> UInt64 {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return DockerJSON.byteCount(object?["SpaceReclaimed"])
    }

    /// `filters={"dangling":["false"]}` URL-encoded — widens /images/prune from
    /// dangling-only to every image no container references ("old images").
    static let unusedImagesFilter = "%7B%22dangling%22%3A%5B%22false%22%5D%7D"

    // MARK: - Container ↔ network membership (a container can join several)

    func connectNetwork(_ networkName: String, containerID: String, completion: @escaping (String?) -> Void) {
        networkMembership("connect", network: networkName, containerID: containerID, completion: completion)
    }

    func disconnectNetwork(_ networkName: String, containerID: String, completion: @escaping (String?) -> Void) {
        networkMembership("disconnect", network: networkName, containerID: containerID, completion: completion)
    }

    private func networkMembership(_ verb: String, network: String, containerID: String,
                                   completion: @escaping (String?) -> Void) {
        postJSON(path: "/networks/\(network)/\(verb)", json: ["Container": containerID]) { result in
            switch result {
            case .failure(let error):
                completion(error.localizedDescription)
            case .success(let response):
                if (200..<300).contains(response.status) {
                    completion(nil)
                } else {
                    let message = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["message"] as? String
                    completion(message ?? "HTTP \(response.status)")
                }
            }
        }
    }

    func fetchLogs(id: String, completion: @escaping (String) -> Void) {
        requestData(method: "GET", path: "/containers/\(id)/logs?stdout=true&stderr=true&tail=400") { result in
            guard case .success(let response) = result else {
                completion("(could not fetch logs)")
                return
            }
            completion(DockerLogDemuxer.demux(response.body))
        }
    }
}
