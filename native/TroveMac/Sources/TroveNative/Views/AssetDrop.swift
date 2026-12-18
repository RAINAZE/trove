import AppKit
import UniformTypeIdentifiers

enum AssetDrop {
    static let type = UTType(exportedAs: TroveDragPasteboardType.itemId.rawValue, conformingTo: .utf8PlainText)

    static func hasItemID(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(type.identifier)
    }

    @MainActor
    static func reportIncomplete(in state: AppState) {
        state.showToast(TroveL10n.t("sidebar.drop.incomplete", fallback: "无法在当前库中读取全部素材，已取消本次拖放。"), severity: .warning)
    }

    // Unmatched files inside a managed package must never be re-imported as external sources.
    @MainActor
    static func validateResolution(_ result: (matchedIds: [String], externalURLs: [URL]), in state: AppState) -> Bool {
        if !state.isInPlaceLibrary && result.externalURLs.contains(where: {
            ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: state.libraryPath)
        }) {
            reportIncomplete(in: state)
            return false
        }
        if state.containsLockedItems(result.matchedIds) {
            state.showLockedVaultBlockedToast()
            return false
        }
        return true
    }

    // Providers finish on arbitrary queues. Keep their drag order even when one is slow.
    private final class Batch<Value: Sendable>: @unchecked Sendable {
        let group = DispatchGroup()
        private let lock = NSLock()
        private var values: [Value?]

        init(count: Int) { values = Array(repeating: nil, count: count) }

        func finish(_ value: Value?, at index: Int) {
            lock.withLock { values[index] = value }
            group.leave()
        }

        func complete() -> [Value]? {
            lock.withLock {
                let loaded = values.compactMap { $0 }
                return loaded.count == values.count ? loaded : nil
            }
        }
    }

    @MainActor
    static func receiveFiles(
        _ providers: [NSItemProvider], in state: AppState,
        perform: @escaping @MainActor ([URL]) -> Void
    ) -> Bool {
        guard !providers.isEmpty, !state.privacyVault.isPrivacyShieldActive else { return false }
        let lib = state.libHandle
        let batch = Batch<URL>(count: providers.count)
        for (index, provider) in providers.enumerated() {
            let format = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? UTType.fileURL : .folder
            batch.group.enter()
            provider.loadItem(forTypeIdentifier: format.identifier, options: nil) { item, error in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let string = item as? String {
                    url = URL(string: string)
                } else {
                    url = item as? URL
                }
                batch.finish(error == nil && url?.isFileURL == true ? url : nil, at: index)
            }
        }
        batch.group.notify(queue: .main) {
            guard state.libHandle === lib, !state.privacyVault.isPrivacyShieldActive else { return }
            guard let urls = batch.complete() else {
                state.showToast(TroveL10n.t("sidebar.drop.files_unavailable", fallback: "无法读取全部文件，已取消本次拖放。"), severity: .warning)
                return
            }
            perform(urls)
        }
        return true
    }

    /// Start every load during the drop. Call the destination only for a complete batch.
    @MainActor
    static func receive(
        _ providers: [NSItemProvider], in state: AppState, allowPlainText: Bool = false,
        perform: @escaping @MainActor ([String]) -> Void
    ) -> Bool {
        guard !providers.isEmpty, let lib = state.libHandle, !state.privacyVault.isPrivacyShieldActive else { return false }
        let batch = Batch<String>(count: providers.count)
        for (index, provider) in providers.enumerated() {
            let format = allowPlainText && !hasItemID(provider) ? UTType.plainText : type
            batch.group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: format.identifier) { data, error in
                batch.finish(error == nil ? data.flatMap { String(data: $0, encoding: .utf8) } : nil, at: index)
            }
        }
        batch.group.notify(queue: .main) {
            guard state.libHandle === lib, !state.privacyVault.isPrivacyShieldActive else { return }
            guard let payloads = batch.complete() else { reportIncomplete(in: state); return }
            let index = state.itemIndexMap(for: lib)
            var ids: [String] = []
            ids.reserveCapacity(payloads.count)
            var seen = Set<String>()
            for payload in payloads {
                if index[payload] != nil {
                    if seen.insert(payload).inserted { ids.append(payload) }
                    continue
                }
                let parts = payload.split { $0.isNewline || (allowPlainText && $0 == ",") }
                guard !parts.isEmpty else { reportIncomplete(in: state); return }
                ids.reserveCapacity(ids.count + parts.count)
                seen.reserveCapacity(ids.count + parts.count)
                for part in parts {
                    var id = String(part)
                    if index[id] == nil {
                        id = id.trimmingCharacters(in: .whitespaces)
                        guard index[id] != nil else { reportIncomplete(in: state); return }
                    }
                    if seen.insert(id).inserted { ids.append(id) }
                }
            }
            guard !state.containsLockedItems(ids) else {
                state.showLockedVaultBlockedToast()
                return
            }
            perform(ids)
        }
        return true
    }
}
