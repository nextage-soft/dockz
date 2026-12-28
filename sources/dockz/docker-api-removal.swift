import Foundation

/// Reading what a bulk removal would delete, and deleting exactly that.
extension DockerAPIClient {
    /// nil when any of the lists could not be read: a missing container list
    /// would make everything look unused.
    func removalInventory(completion: @escaping (RemovalPlan.Inventory?) -> Void) {
        listAllContainers { containers in
            guard let containers else { return completion(nil) }
            self.listImages { images in
                guard let images else { return completion(nil) }
                self.listNetworks { networks in
                    guard let networks else { return completion(nil) }
                    self.listVolumes { volumes in
                        guard let volumes else { return completion(nil) }
                        completion(.init(containers: containers, images: images, networks: networks, volumes: volumes))
                    }
                }
            }
        }
    }

    func carryOut(_ plan: RemovalPlan, completion: @escaping (RemovalOutcome) -> Void) {
        var outcome = RemovalOutcome()
        var steps: [(title: String, count: Int, run: (@escaping (String?, UInt64) -> Void) -> Void)] = []
        for kind in plan.kinds {
            let items = plan.items(of: kind)
            switch kind {
            case .images where plan.imageRemoval != .each:
                let path = plan.imageRemoval == .untagged ? "/images/prune" : "/images/prune?filters=\(Self.unusedImagesFilter)"
                steps.append(("images", items.count, { done in self.prune(path, completion: done) }))
            case .buildCache:
                steps.append(("build cache", 1, { done in self.prune("/build/prune?all=1", completion: done) }))
            case .containers, .images, .networks, .volumes:
                for item in items {
                    steps.append((item.title, 1, { done in self.deleteListed(item) { done($0, 0) } }))
                }
            }
        }
        func next(_ index: Int) {
            guard index < steps.count else { return completion(outcome) }
            let step = steps[index]
            step.run { error, freed in
                outcome.freedBytes += freed
                if let error { outcome.failures.append("\(step.title): \(error)") } else { outcome.removed += step.count }
                next(index + 1)
            }
        }
        next(0)
    }

    /// Forced only for a container listed as running: anything that came into
    /// use since it was listed is refused by the engine and stays.
    private func deleteListed(_ item: RemovalPlan.Item, completion: @escaping (String?) -> Void) {
        let path: String
        switch item.kind {
        case .containers: path = "/containers/\(item.reference)?force=\(item.force)&v=false"
        case .images: path = "/images/\(item.reference)"
        case .networks: path = "/networks/\(item.reference)"
        case .volumes: path = "/volumes/\(item.reference)"
        case .buildCache: return completion("cannot be removed on its own")
        }
        requestData(method: "DELETE", path: path) { result in
            switch result {
            case .failure(let error): completion(error.localizedDescription)
            // Gone already is what was asked for.
            case .success(let response) where response.status < 300 || response.status == 404: completion(nil)
            case .success(let response): completion(Self.errorMessage(response))
            }
        }
    }
}
