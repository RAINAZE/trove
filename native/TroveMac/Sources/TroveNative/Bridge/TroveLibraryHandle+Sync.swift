import Foundation

extension TroveLibraryHandle {
    // MARK: - iCloud & Sync Control Plane (Zero-Slot FFI Reuse)

    func syncSuspendStore() -> SyncStoreSuspendResult? {
        guard let res = workflowMutate(op: "sync.suspend_store", payload: [:]) else { return nil }
        let d = FFIJSON.unwrapData(res)
        let ok = FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
        return SyncStoreSuspendResult(
            ok: ok,
            suspended: FFIJSON.bool(d, "suspended", "storeSuspended") ?? ok,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            ino: FFIJSON.uint64(d, "ino") ?? 0
        )
    }

    func syncResumeStore() -> SyncStoreResumeResult? {
        workflowMutate(op: "sync.resume_store", payload: [:]).map(Self.parseSyncStoreResumeResult)
    }

    func syncReopenIfReplaced() -> SyncStoreResumeResult? {
        workflowMutate(op: "sync.reopen_if_replaced", payload: [:]).map(Self.parseSyncStoreResumeResult)
    }

    @discardableResult
    func syncSetDeviceInfo(deviceId: String, hostName: String) -> Bool {
        guard let res = workflowMutate(
            op: "sync.set_device_info",
            payload: ["deviceId": deviceId, "hostName": hostName]
        ) else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
    }

    func syncStatus() -> SyncStatusSnapshot? {
        guard let res = workflowGet(section: "sync_status"), (res["status"] as? String) != "error" else { return nil }
        let d = FFIJSON.unwrapData(res)
        return SyncStatusSnapshot(
            isCloudPath: FFIJSON.bool(d, "isCloudPath", "is_cloud_path") ?? false,
            cloudProvider: FFIJSON.str(d, "cloudProvider", "cloud_provider"),
            syncSafeMode: FFIJSON.bool(d, "syncSafeMode", "sync_safe_mode") ?? false,
            storeSuspended: FFIJSON.bool(d, "storeSuspended", "store_suspended") ?? false,
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            lastWriterDevice: FFIJSON.str(d, "lastWriterDevice", "last_writer_device"),
            lastWriterHost: FFIJSON.str(d, "lastWriterHost", "last_writer_host"),
            lastWriterTsMs: FFIJSON.int64(d, "lastWriterTsMs", "last_writer_ts_ms"),
            isCatalogDataless: FFIJSON.bool(d, "isCatalogDataless", "is_catalog_dataless") ?? false
        )
    }

    func syncDatalessStats() -> SyncDatalessStats? {
        guard let res = workflowGet(section: "sync_dataless_stats"), (res["status"] as? String) != "error" else { return nil }
        let d = FFIJSON.unwrapData(res)
        return SyncDatalessStats(
            evictedCount: FFIJSON.int(d, "evictedCount", "evicted_count") ?? 0,
            evictedBytes: FFIJSON.int64(d, "evictedBytes", "evicted_bytes") ?? 0,
            localCount: FFIJSON.int(d, "localCount", "local_count") ?? 0,
            localBytes: FFIJSON.int64(d, "localBytes", "local_bytes") ?? 0,
            evictedItemIds: FFIJSON.strArray(d, "evictedItemIds", "evicted_item_ids") ?? [],
            truncated: FFIJSON.bool(d, "truncated") ?? false
        )
    }

    private static func parseSyncStoreResumeResult(from res: [String: Any]) -> SyncStoreResumeResult {
        let d = FFIJSON.unwrapData(res)
        let ok = FFIJSON.bool(d, "ok") ?? FFIJSON.isSuccess(res)
        return SyncStoreResumeResult(
            ok: ok,
            resumed: FFIJSON.bool(d, "resumed") ?? ok,
            reloaded: FFIJSON.bool(d, "reloaded") ?? false,
            inodeChanged: FFIJSON.bool(d, "inodeChanged", "inode_changed") ?? false,
            dataVersionChanged: FFIJSON.bool(d, "dataVersionChanged", "data_version_changed") ?? false,
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            itemCount: FFIJSON.int(d, "itemCount", "item_count") ?? 0,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0
        )
    }

    // MARK: - Cloud Sync Conflict Inspect & Semantic Resolve

    func inspectSyncConflicts(extraConflictPaths: [String] = []) -> SyncConflictInspectReport? {
        var params: [String: Any] = [:]
        if !extraConflictPaths.isEmpty { params["extraConflictPaths"] = extraConflictPaths }
        guard let d = runActionOK(name: "conflict.inspect", params: params) else { return nil }
        let diffs: [SyncConflictSqliteDiff] = (FFIJSON.dictArray(d, "sqliteDiffs", "sqlite_diffs") ?? []).compactMap { row in
            guard let cf = FFIJSON.str(row, "conflictFile", "conflict_file") else { return nil }
            let newerC = FFIJSON.int(row, "newerInConflict", "newer_in_conflict") ?? 0
            let newerP = FFIJSON.int(row, "newerInPrimary", "newer_in_primary") ?? 0
            let sameTs = FFIJSON.int(row, "divergedSameTs", "diverged_same_ts") ?? 0
            return SyncConflictSqliteDiff(
                conflictFile: cf,
                primaryCount: FFIJSON.int(row, "primaryAssets", "primary_assets") ?? 0,
                conflictCount: FFIJSON.int(row, "conflictAssets", "conflict_assets") ?? 0,
                onlyInPrimary: FFIJSON.int(row, "onlyInPrimary", "only_in_primary") ?? 0,
                onlyInConflict: FFIJSON.int(row, "onlyInConflict", "only_in_conflict") ?? 0,
                modifiedBoth: newerC + newerP + sameTs,
                conflictNewerCount: newerC,
                error: FFIJSON.str(row, "error"),
                samples: (FFIJSON.dictArray(row, "samples") ?? []).compactMap {
                    guard let data = try? JSONSerialization.data(withJSONObject: $0) else { return nil }
                    return try? JSONDecoder().decode(SyncConflictSample.self, from: data)
                }
            )
        }
        return SyncConflictInspectReport(
            hasConflict: FFIJSON.bool(d, "hasConflict", "has_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            sqliteDiffs: diffs
        )
    }

    func resolveSyncConflicts(
        strategy: String,
        conflictFile: String? = nil,
        extraConflictPaths: [String] = [],
        journalDir: String? = nil
    ) -> (report: SyncConflictResolveReport?, errorMessage: String?) {
        var params: [String: Any] = ["strategy": strategy, "force": true]
        if let conflictFile, !conflictFile.isEmpty { params["conflict_file"] = conflictFile }
        if !extraConflictPaths.isEmpty { params["extraConflictPaths"] = extraConflictPaths }
        guard let res = runAction(name: "conflict.resolve", params: params, journalDir: journalDir) else {
            return (nil, Self.lastError()?.displayText ?? "冲突恢复调用失败")
        }
        guard FFIJSON.isSuccess(res) else {
            return (nil, FFIJSON.str(res, "message") ?? "冲突恢复失败")
        }
        let d = FFIJSON.unwrapData(res)
        return (SyncConflictResolveReport(
            strategy: FFIJSON.str(d, "strategy") ?? strategy,
            archivedFiles: FFIJSON.strArray(d, "archivedFiles", "archived_files") ?? [],
            archiveDir: FFIJSON.str(d, "archiveDir", "archive_dir") ?? "",
            mergedInserted: FFIJSON.int(d, "mergedInserted", "merged_inserted") ?? 0,
            mergedUpdated: FFIJSON.int(d, "mergedUpdated", "merged_updated") ?? 0,
            remainingConflicts: FFIJSON.strArray(d, "remainingConflicts", "remaining_conflicts") ?? []
        ), nil)
    }
}
