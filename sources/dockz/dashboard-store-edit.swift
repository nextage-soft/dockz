import Foundation

/// Portainer-style "Edit & Recreate": docker cannot change env/volumes/ports
/// of an existing container, so the edited config is validated by creating a
/// temporary container first, then the old one is removed and the new one
/// takes over its name.
extension DashboardStore {
    struct EditContainerPayload: Identifiable {
        let id: String            // container id being edited
        let originalName: String
        let form: RunContainerForm
        let baseInspect: [String: Any]
    }

    /// Wrapper so the duplicate form can drive `.sheet(item:)`.
    struct DuplicatePayload: Identifiable {
        let id = UUID()
        var form: RunContainerForm
    }

    /// Prefills the run form from an existing container. The name gets a
    /// "-copy" suffix and host ports are cleared — duplicating them verbatim
    /// would collide with the original the moment the copy starts.
    func beginDuplicateContainer(_ container: ContainerSummary) {
        guard let api = requireAPI() else { return }
        api.inspectContainerDict(id: container.id, completion: fromThisEngine { store, inspect in
            guard let inspect else {
                store.lastError = "Could not inspect \(container.name)"
                return
            }
            var form = ContainerConfigBuilder.formFromInspect(inspect)
            form.name = form.name.isEmpty ? "" : "\(form.name)-copy"
            form.portsText = ""
            store.duplicatePayload = DuplicatePayload(form: form)
        })
    }

    func beginEditContainer(_ container: ContainerSummary) {
        guard let api = requireAPI() else { return }
        api.inspectContainerDict(id: container.id, completion: fromThisEngine { store, inspect in
            guard let inspect else {
                store.lastError = "Could not inspect \(container.name)"
                return
            }
            store.editPayload = EditContainerPayload(
                id: container.id,
                originalName: container.name,
                form: ContainerConfigBuilder.formFromInspect(inspect),
                baseInspect: inspect
            )
        })
    }

    func applyEditedContainer(_ payload: EditContainerPayload, form: RunContainerForm, completion: @escaping (Bool) -> Void) {
        run(busyKey: "edit-container", then: { [weak self] success in
            self?.closeDetail()
            completion(success)
        }) { api, finish in
            replaceContainer(payload, with: form, api: api, finish: finish)
        }
    }

    private func replaceContainer(_ payload: EditContainerPayload, with form: RunContainerForm,
                                  api: DockerAPIClient, finish: @escaping (String?) -> Void) {
        let merged = ContainerConfigBuilder.mergeForEdit(base: payload.baseInspect, form: form)
        let finalName = form.name.trimmingCharacters(in: .whitespaces).isEmpty
            ? payload.originalName
            : form.name.trimmingCharacters(in: .whitespaces)
        let temporaryName = "\(payload.originalName)-dockz-edit"

        // Clear any leftover from a previously failed edit, then validate the
        // new config by creating the replacement under a temporary name.
        let auth = pullAuthHeader(forImageRef: form.image)
        api.removeContainer(id: temporaryName) { _ in
            api.createContainer(name: temporaryName, config: merged, pullAuthHeader: auth) { newID, createError in
                guard let newID else {
                    finish("Edit not applied (old container untouched): \(createError ?? "create failed")")
                    return
                }
                let primary = form.network.trimmingCharacters(in: .whitespaces)
                let extras = form.extraNetworks.filter { $0 != (primary.isEmpty ? "bridge" : primary) }
                api.connectNetworks(extras, containerID: newID) { networkWarning in
                api.removeContainer(id: payload.id) { removeError in
                    if let removeError {
                        api.removeContainer(id: newID) { _ in }
                        finish("Could not replace container: \(removeError)")
                        return
                    }
                    api.renameContainer(id: newID, to: finalName) { renameError in
                        api.containerAction("start", id: newID) { startError in
                            if let renameError {
                                finish("Recreated as \(temporaryName) — \(renameError)")
                            } else if let startError {
                                finish("Recreated but failed to start: \(startError)")
                            } else {
                                finish(networkWarning)
                            }
                        }
                    }
                }
                }
            }
        }
    }
}
