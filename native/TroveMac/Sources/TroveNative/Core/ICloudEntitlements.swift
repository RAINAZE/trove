import Foundation
import Security

/// Runtime snapshot of Apple code-signing entitlements for the running process.
/// Guarantees zero AMFI SIGKILL on ad-hoc/CLT builds and zero uncaught Obj-C `NSException`
/// when guarding Tier 2 APIs (`CloudKit`, `NSUbiquitousKeyValueStore`, app ubiquity container).
struct ICloudEntitlementsSnapshot: Equatable, Sendable {
    let hasCloudDocuments: Bool
    let hasKeyValueStore: Bool
    let hasCloudKit: Bool
    let hasEmbeddedProvisioningProfile: Bool
    let icloudServices: [String]
    let containerIdentifiers: [String]
    let kvStoreIdentifier: String?
    let teamIdentifier: String?

    var supportsTierB: Bool {
        hasCloudDocuments || hasKeyValueStore || hasCloudKit
    }

    var isAdHocOrUnprofiled: Bool {
        !hasEmbeddedProvisioningProfile || (teamIdentifier?.isEmpty ?? true)
    }

    var activeTierSummary: String {
        if hasCloudKit && hasKeyValueStore {
            return TroveL10n.t("icloud.tier.full", fallback: "iCloud 完整云同步")
        }
        if hasKeyValueStore || hasCloudDocuments {
            return TroveL10n.t("icloud.tier.docs_prefs", fallback: "iCloud 云文档与偏好同步")
        }
        return TroveL10n.t("icloud.tier.drive_native", fallback: "iCloud Drive 原生同步")
    }

    var provisioningStatusText: String {
        if supportsTierB {
            return TroveL10n.t("icloud.provisioning.tier_b", fallback: "已启用 iCloud Drive 文件同步与跨设备偏好自动同步。")
        }
        return TroveL10n.t(
            "icloud.provisioning.drive_only",
            fallback: "已启用原生 iCloud Drive 文件同步、按需下载与冲突保护；跨设备偏好配置可通过便携文件在 iCloud Drive 间同步。"
        )
    }
}

enum ICloudEntitlements {
    /// Cached once per process launch (entitlements are immutable for a running Mach-O).
    static let current: ICloudEntitlementsSnapshot = inspectCurrentProcess()

    static func inspectCurrentProcess() -> ICloudEntitlementsSnapshot {
        let profileURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("embedded.provisionprofile")
        let hasProfile = FileManager.default.fileExists(atPath: profileURL.path)

        var selfCode: SecCode?
        let copyStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard copyStatus == errSecSuccess, let code = selfCode else {
            return emptySnapshot(hasProfile: hasProfile)
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let sCode = staticCode else {
            return emptySnapshot(hasProfile: hasProfile)
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(sCode, infoFlags, &infoCF)
        guard infoStatus == errSecSuccess,
              let info = infoCF as? [String: Any]
        else {
            return emptySnapshot(hasProfile: hasProfile)
        }

        let teamId = (info[kSecCodeInfoTeamIdentifier as String] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }

        let entitlements = (info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]) ?? [:]
        let services = (entitlements["com.apple.developer.icloud-services"] as? [String]) ?? []
        let icloudContainers = (entitlements["com.apple.developer.icloud-container-identifiers"] as? [String]) ?? []
        let ubiquityContainers = (entitlements["com.apple.developer.ubiquity-container-identifiers"] as? [String]) ?? []
        var mergedContainers: [String] = []
        var seen = Set<String>()
        for c in icloudContainers + ubiquityContainers where !c.isEmpty && seen.insert(c).inserted {
            mergedContainers.append(c)
        }

        let kvId = (entitlements["com.apple.developer.ubiquity-kvstore-identifier"] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }

        let hasDocs = hasProfile
            && !mergedContainers.isEmpty
            && (services.contains("CloudDocuments") || !ubiquityContainers.isEmpty)
        let hasCK = hasProfile
            && !icloudContainers.isEmpty
            && services.contains("CloudKit")
        let hasKVS = hasProfile && kvId != nil

        return ICloudEntitlementsSnapshot(
            hasCloudDocuments: hasDocs,
            hasKeyValueStore: hasKVS,
            hasCloudKit: hasCK,
            hasEmbeddedProvisioningProfile: hasProfile,
            icloudServices: services,
            containerIdentifiers: mergedContainers,
            kvStoreIdentifier: kvId,
            teamIdentifier: teamId
        )
    }

    private static func emptySnapshot(hasProfile: Bool) -> ICloudEntitlementsSnapshot {
        ICloudEntitlementsSnapshot(
            hasCloudDocuments: false,
            hasKeyValueStore: false,
            hasCloudKit: false,
            hasEmbeddedProvisioningProfile: hasProfile,
            icloudServices: [],
            containerIdentifiers: [],
            kvStoreIdentifier: nil,
            teamIdentifier: nil
        )
    }
}
