import AppKit
import Foundation

extension DashboardStore {
    // MARK: - Run container

    func runContainer(_ form: RunContainerForm, completion: @escaping (Bool) -> Void) {
        guard !form.image.trimmingCharacters(in: .whitespaces).isEmpty else {
            completion(false)
            return
        }
        let config = ContainerConfigBuilder.buildCreateConfig(form)
        let auth = pullAuthHeader(forImageRef: form.image)
        let primary = form.network.isEmpty ? "bridge" : form.network
        let extras = form.extraNetworks.filter { $0 != primary }
        run(busyKey: "run-container", then: completion) { api, done in
            api.createAndStartContainer(name: form.name, config: config, pullAuthHeader: auth,
                                        extraNetworks: extras, completion: done)
        }
    }

    // MARK: - Pull image

    func pullImage(reference: String) {
        guard !reference.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        run(busyKey: "pull-image", errorPrefix: "Pull failed: ") { api, done in
            api.pullImage(reference: reference, authHeader: pullAuthHeader(forImageRef: reference), completion: done)
        }
    }

    // MARK: - Restart policy

    func updateRestartPolicy(_ policy: String) {
        guard let container = selectedContainer else { return }
        run(busyKey: container.id) { api, done in
            api.updateRestartPolicy(id: container.id, policy: policy, completion: done)
        }
    }

    // MARK: - Networks

    func createNetwork(name: String) {
        run(busyKey: "create-network") { api, done in api.createNetwork(name: name, completion: done) }
    }

    func removeNetwork(_ network: NetworkSummary) {
        run(busyKey: network.id) { api, done in
            api.requestData(method: "DELETE", path: "/networks/\(network.id)") { result in
                switch result {
                case .failure(let error): done(error.localizedDescription)
                case .success(let response): done(response.status < 300 ? nil : "HTTP \(response.status)")
                }
            }
        }
    }

    func pruneNetworks() {
        run(busyKey: "prune-networks") { api, done in
            api.requestData(method: "POST", path: "/networks/prune") { result in
                switch result {
                case .failure(let error): done(error.localizedDescription)
                case .success: done(nil)
                }
            }
        }
    }

    func openNetworkInspect(_ network: NetworkSummary) {
        guard let api = requireAPI() else { return }
        api.inspectNetwork(id: network.id, completion: fromThisEngine { store, json in
            store.imageInspect = ImageInspectPayload(id: network.id, title: "network: \(network.name)", json: json)
        })
    }

}
