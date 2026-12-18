import Combine
import Foundation

/// Decoupled iCloud / Cloud Sync state store (residency map, conflicts, soft leases, logs, and policy).
/// Held as a `let` constant by `AppState` so per-item iCloud residency updates and sync polling
/// only invalidate cloud-aware strips, badges, and settings views.
@MainActor
final class CloudSyncStore: ObservableObject {
    @Published var cloudSyncState: CloudSyncState = .local
    @Published var cloudStorageSummary: CloudStorageSummary = .empty
    @Published var cloudItemResidencyById: [String: CloudItemResidency] = [:]
    @Published var cloudOnlyCount: Int = 0
    @Published var cloudConflictVersions: [CloudVersionDescriptor] = []
    @Published var cloudSoftLeasePeer: CloudSoftLeaseInfo? = nil
    @Published var cloudSyncLogs: [CloudSyncLogEntry] = []
    @Published var discoveredICloudLibraries: [URL] = []
    @Published var isCloudSyncPaused: Bool = false
    @Published var cloudFilterMode: CloudFilterMode = .all
    @Published var isHydratingLibraryIndex: Bool = false
    @Published var cloudSyncPolicy: ICloudSyncPolicy = ICloudSyncPolicy.load()
}
