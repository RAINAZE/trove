import Darwin
import Foundation
import NetFS

/// Errors surfaced when explicitly remounting a disconnected SMB/NFS/AFP network volume.
enum NetworkVolumeMountError: LocalizedError, Equatable, Sendable {
    case missingRemountURL
    case invalidRemountURL(String)
    case userActionRequired
    case mountFailed(status: Int32, message: String)
    case cancelled
    case mountPointUnavailable

    var errorDescription: String? {
        switch self {
        case .missingRemountURL:
            return TroveL10n.t("netvol.err.missing_url", fallback: "未记录该网络卷的重连地址，请在 Finder 按 ⌘K 连接服务器后重试")
        case .invalidRemountURL(let raw):
            return TroveL10n.f("netvol.err.invalid_url", fallback: "无效的网络卷地址：%@", raw)
        case .userActionRequired:
            return TroveL10n.t("netvol.err.user_action_required", fallback: "网络卷重连必须由用户主动触发")
        case .mountFailed(let status, let message):
            return TroveL10n.f("netvol.err.mount_failed", fallback: "连接网络卷失败（错误码 %d）：%@", status, message)
        case .cancelled:
            return TroveL10n.t("netvol.err.cancelled", fallback: "已取消连接网络卷")
        case .mountPointUnavailable:
            return TroveL10n.t("netvol.err.mount_point_unavailable", fallback: "网络卷已连接，但未能解析本地挂载路径")
        }
    }
}

/// Resolved local mount paths after a successful NetFS remount.
struct NetworkVolumeMountResult: Equatable, Sendable {
    let mountPointURL: URL
    let resolvedLibraryURL: URL
    let allMountPoints: [String]
}

/// Asynchronous NetFS remount wrapper.
/// Strictly triggered ONLY by explicit user action (e.g. clicking "重新连接网络卷") —
/// never silently invoked during launch or background polling.
/// Credentials are never stored by Trove; macOS Keychain & native NetFS auth handle authentication.
final class NetworkVolumeMounter: @unchecked Sendable {
    static let shared = NetworkVolumeMounter()

    private let callbackQueue = DispatchQueue(
        label: "com.trove.native.netfs.mounter",
        qos: .userInitiated
    )

    private static let supportedSchemes: Set<String> = [
        "smb",
        "cifs",
        "nfs",
        "afp",
        "webdav",
        "webdavs",
        "http",
        "https",
    ]

    /// Attempts to remount a network volume described by `record`.
    /// Must only be called with `userInitiated: true` from an explicit user interaction.
    func remount(
        record: NetworkVolumeBookmarkRecord,
        userInitiated: Bool,
        allowAuthUI: Bool = true
    ) async -> Result<NetworkVolumeMountResult, NetworkVolumeMountError> {
        guard userInitiated else {
            return .failure(.userActionRequired)
        }

        // Fast-path: if the library directory is already back online on a real network mount, return immediately.
        let expectedURL = URL(fileURLWithPath: record.libraryPath, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expectedURL.path, isDirectory: &isDir),
           isDir.boolValue
        {
            let probe = NetworkVolumeBookmarkStore.probeVolume(at: expectedURL)
            if probe.isNetworkVolume {
                let mpURL = URL(fileURLWithPath: probe.mountPoint ?? expectedURL.path, isDirectory: true)
                    .standardizedFileURL
                return .success(NetworkVolumeMountResult(
                    mountPointURL: mpURL,
                    resolvedLibraryURL: expectedURL,
                    allMountPoints: [mpURL.path]
                ))
            }
        }

        guard let rawURLString = record.remountURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURLString.isEmpty
        else {
            return .failure(.missingRemountURL)
        }

        guard let sanitized = NetworkVolumeBookmarkStore.sanitizeRemountURLString(rawURLString),
              let shareURL = URL(string: sanitized),
              let scheme = shareURL.scheme?.lowercased(),
              Self.supportedSchemes.contains(scheme)
        else {
            return .failure(.invalidRemountURL(rawURLString))
        }

        return await mountURLAsync(
            shareURL: shareURL,
            mountSubpath: record.mountSubpath,
            allowAuthUI: allowAuthUI
        )
    }

    /// Invokes `NetFSMountURLAsync` off the main thread with soft-mount semantics, loopback disabled,
    /// and macOS Keychain / optional interactive auth dialog.
    func mountURLAsync(
        shareURL: URL,
        mountSubpath: String? = nil,
        allowAuthUI: Bool = true
    ) async -> Result<NetworkVolumeMountResult, NetworkVolumeMountError> {
        guard let scheme = shareURL.scheme?.lowercased(),
              Self.supportedSchemes.contains(scheme)
        else {
            return .failure(.invalidRemountURL(shareURL.absoluteString))
        }

        let openOpts = NSMutableDictionary()
        openOpts[kNetFSAllowLoopbackKey as String] = kCFBooleanFalse
        openOpts[kNAUIOptionKey as String] = allowAuthUI ? kNAUIOptionAllowUI : kNAUIOptionNoUI

        let mountOpts = NSMutableDictionary()
        mountOpts[kNetFSSoftMountKey as String] = kCFBooleanTrue

        final class MountRequestBox: @unchecked Sendable {
            private let lock = NSLock()
            var requestId: AsyncRequestID? = nil
            var completed: Bool = false

            func setRequestId(_ id: AsyncRequestID?) {
                lock.withLock { self.requestId = id }
            }

            func markCompleted() -> Bool {
                lock.withLock {
                    if completed { return false }
                    completed = true
                    return true
                }
            }

            func takeRequestIdForCancel() -> AsyncRequestID? {
                lock.withLock {
                    if completed { return nil }
                    return requestId
                }
            }
        }

        let box = MountRequestBox()
        let queue = callbackQueue

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Result<NetworkVolumeMountResult, NetworkVolumeMountError>, Never>) in
                var reqId: AsyncRequestID? = nil
                let launchStatus = NetFSMountURLAsync(
                    shareURL as CFURL,
                    nil,
                    nil,
                    nil,
                    openOpts as CFMutableDictionary,
                    mountOpts as CFMutableDictionary,
                    &reqId,
                    queue
                ) { status, _, mountpointsRef in
                    guard box.markCompleted() else { return }
                    if status == ECANCELED || status == -128 {
                        cont.resume(returning: .failure(.cancelled))
                        return
                    }
                    guard status == 0 else {
                        let msg = Self.describeMountStatus(status)
                        cont.resume(returning: .failure(.mountFailed(status: Int32(status), message: msg)))
                        return
                    }
                    let paths = Self.extractMountPointPaths(from: mountpointsRef)
                    guard let firstPath = paths.first, !firstPath.isEmpty else {
                        cont.resume(returning: .failure(.mountPointUnavailable))
                        return
                    }
                    let mpURL = URL(fileURLWithPath: firstPath, isDirectory: true).standardizedFileURL
                    let resolvedURL: URL
                    if let sub = mountSubpath?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                       !sub.isEmpty
                    {
                        resolvedURL = mpURL.appendingPathComponent(sub, isDirectory: true).standardizedFileURL
                    } else {
                        resolvedURL = mpURL
                    }
                    cont.resume(returning: .success(NetworkVolumeMountResult(
                        mountPointURL: mpURL,
                        resolvedLibraryURL: resolvedURL,
                        allMountPoints: paths
                    )))
                }

                if launchStatus != 0 {
                    if box.markCompleted() {
                        if launchStatus == ECANCELED || launchStatus == -128 {
                            cont.resume(returning: .failure(.cancelled))
                        } else {
                            let msg = Self.describeMountStatus(launchStatus)
                            cont.resume(returning: .failure(.mountFailed(status: Int32(launchStatus), message: msg)))
                        }
                    }
                } else {
                    box.setRequestId(reqId)
                }
            }
        } onCancel: {
            if let reqId = box.takeRequestIdForCancel() {
                _ = NetFSMountURLCancel(reqId)
            }
        }
    }

    private static func extractMountPointPaths(from cfArray: CFArray?) -> [String] {
        guard let cfArray else { return [] }
        let nsArray = cfArray as NSArray
        var result: [String] = []
        result.reserveCapacity(nsArray.count)
        for elem in nsArray {
            if let s = elem as? String, !s.isEmpty {
                result.append(s)
            } else if let url = elem as? URL, !url.path.isEmpty {
                result.append(url.path)
            }
        }
        return result
    }

    private static func describeMountStatus(_ status: Int32) -> String {
        if status > 0, let cStr = strerror(status) {
            return String(cString: cStr)
        }
        return NSError(domain: NSOSStatusErrorDomain, code: Int(status)).localizedDescription
    }
}
