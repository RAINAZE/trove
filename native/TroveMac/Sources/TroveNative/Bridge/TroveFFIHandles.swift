import CTroveFFI
import Foundation

struct TroveLastError: Sendable, Equatable {
    let code: String
    let message: String
    let detail: String?

    var displayText: String {
        if let detail, !detail.isEmpty, !message.contains(detail) {
            return "\(message)（\(detail)）"
        }
        return message
    }
}

// MARK: - Library Handle

final class TroveLibraryHandle: @unchecked Sendable {
    private static let briefDecoder = JSONDecoder()

    let ptr: OpaquePointer
    let path: String
    let cacheDir: String?

    private init(rawPtr: OpaquePointer, path: String, cacheDir: String?) {
        self.ptr = rawPtr
        self.path = path
        self.cacheDir = cacheDir
    }

    init?(path: String, cacheDir: String?) {
        let raw: OpaquePointer? = path.withCString { pPtr in
            FFIJSON.withOptionalCString(cacheDir) { trove_lib_open(pPtr, $0) }
        }
        guard let valid = raw else { return nil }
        self.ptr = valid
        self.path = path
        self.cacheDir = cacheDir
    }

    deinit {
        trove_lib_free(ptr)
    }

    var rev: UInt64 { trove_lib_rev(ptr) }
    var cacheHit: Bool { trove_lib_cache_hit(ptr) != 0 }
    var itemCount: Int { Int(trove_lib_item_count(ptr)) }
    var isWritable: Bool { trove_lib_is_writable(ptr) }
    var lastSelfWriteMs: UInt64 { trove_lib_last_self_write_ms(ptr) }

    @discardableResult
    func reload() -> Bool { trove_lib_reload(ptr) }

    @discardableResult
    func checkpoint(truncate: Bool = true) -> Bool { trove_lib_checkpoint(ptr, truncate) }

    @discardableResult
    func revealItem(itemIdx: UInt32) -> Bool { trove_reveal_item(ptr, itemIdx) }

    // MARK: - In-Place Folder Mount & Reconcile (M3)

    static func openInPlace(
        rootDir: String,
        stateDir: String? = nil,
        options: InPlaceMountOptions = InPlaceMountOptions()
    ) -> TroveLibraryHandle? {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let optsJSON = FFIJSON.encode(options.toJSONObject(), context: "openInPlace.options")
        let raw: OpaquePointer? = rootDir.withCString { rPtr in
            FFIJSON.withOptionalCString(effectiveStateDir) { sPtr in
                FFIJSON.withOptionalCString(optsJSON) { oPtr in
                    trove_lib_open_inplace(rPtr, sPtr, oPtr)
                }
            }
        }
        guard let valid = raw else { return nil }
        return TroveLibraryHandle(rawPtr: valid, path: rootDir, cacheDir: TrovePaths.indexCacheDir().path)
    }

    func reconcilePathsDict(_ changedPaths: [String] = [], fullScan: Bool = false) -> [String: Any]? {
        let pathsJSON = changedPaths.isEmpty ? "[]" : FFIJSON.encode(changedPaths, context: "reconcilePaths")
        let raw = FFIJSON.withOptionalCString(pathsJSON) { trove_lib_reconcile_paths_json(ptr, $0, fullScan) }
        return FFIJSON.decodeDict(raw)
    }

    func reconcilePaths(_ changedPaths: [String] = [], fullScan: Bool = false) -> InPlaceReconcileReport? {
        guard let dict = reconcilePathsDict(changedPaths, fullScan: fullScan),
              (dict["status"] as? String) != "error"
        else { return nil }
        return InPlaceReconcileReport(dict: dict)
    }

    /// Unpacks / merges a `.trovepack` or `.eaglepack` archive via the zero-slot `"pack.import"` workflow op.
    func importAssetPack(
        path: String,
        merge: Bool = true,
        dstPath: String? = nil,
        dryRun: Bool = false
    ) -> [String: Any]? {
        var payload: [String: Any] = [
            "path": path,
            "merge": merge,
            "dryRun": dryRun,
        ]
        if let dstPath, !dstPath.isEmpty {
            payload["dstPath"] = dstPath
        }
        return workflowMutate(op: "pack.import", payload: payload)
    }

    // MARK: - Structured Thread-Local FFI Error Diagnostics (v0.8.0)

    static func lastError() -> TroveLastError? {
        guard let dict = FFIJSON.decodeDict(trove_last_error_json()),
              let message = FFIJSON.nonEmptyStr(dict, "message")
        else { return nil }
        return TroveLastError(
            code: FFIJSON.str(dict, "code") ?? "error",
            message: message,
            detail: FFIJSON.nonEmptyStr(dict, "detail")
        )
    }

    /// Deterministic non-zero 64-bit stable item UID matching `trove_core::record::item_uid_for_id` (FNV-1a + SplitMix64).
    @inline(__always)
    static func itemUid(forId id: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        h ^= h >> 30
        h = h &* 0xbf58_476d_1ce4_e5b9
        h ^= h >> 27
        h = h &* 0x94d0_49bb_1331_11eb
        h ^= h >> 31
        return h == 0 ? 1 : h
    }

    // MARK: - Managed `.trovelib` Lifecycle & Probing (M2)

    static func createManagedLibrary(path: String, name: String) -> [String: Any]? {
        let raw = path.withCString { pPtr in
            name.withCString { trove_lib_create_managed_json(pPtr, $0) }
        }
        return FFIJSON.decodeDict(raw)
    }

    static func probeLibraryDict(path: String, stateDir: String? = nil) -> [String: Any]? {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let raw = path.withCString { pPtr in
            FFIJSON.withOptionalCString(effectiveStateDir) { trove_lib_probe_json(pPtr, $0) }
        }
        return FFIJSON.decodeDict(raw)
    }

    static func probeLibrary(path: String, stateDir: String? = nil) -> LibraryProbeResult? {
        guard let top = probeLibraryDict(path: path, stateDir: stateDir) else { return nil }
        let d = FFIJSON.unwrapData(top)
        let rawKind = FFIJSON.str(d, "libraryKind", "library_kind") ?? "plain_dir"
        let resolvedPath = FFIJSON.str(d, "path") ?? path
        return LibraryProbeResult(
            path: resolvedPath,
            exists: FFIJSON.bool(d, "exists") ?? FileManager.default.fileExists(atPath: resolvedPath),
            kind: LibraryKind.fromWireString(rawKind),
            rawLibraryKind: rawKind,
            libraryId: FFIJSON.str(d, "libraryId", "library_id"),
            name: FFIJSON.str(d, "name"),
            formatVersion: FFIJSON.int(d, "formatVersion", "format_version"),
            syncSafeMode: FFIJSON.bool(d, "syncSafeMode", "sync_safe_mode"),
            hasSyncConflict: FFIJSON.bool(d, "hasSyncConflict", "has_sync_conflict") ?? false,
            conflictFiles: FFIJSON.strArray(d, "conflictFiles", "conflict_files") ?? [],
            catalogPath: FFIJSON.str(d, "catalogPath", "catalog_path"),
            itemCount: FFIJSON.int(d, "itemCount", "item_count"),
            folderCount: FFIJSON.int(d, "folderCount", "folder_count"),
            tagCount: FFIJSON.int(d, "tagCount", "tag_count"),
            cloudProvider: FFIJSON.str(d, "cloudProvider", "cloud_provider"),
            isCatalogDataless: FFIJSON.bool(d, "isCatalogDataless", "is_catalog_dataless") ?? false,
            storeSuspended: FFIJSON.bool(d, "storeSuspended", "store_suspended") ?? false,
            dataVersion: FFIJSON.uint64(d, "dataVersion", "data_version") ?? 0,
            lastWriterDevice: FFIJSON.str(d, "lastWriterDevice", "last_writer_device"),
            lastWriterHost: FFIJSON.str(d, "lastWriterHost", "last_writer_host"),
            lastWriterTsMs: FFIJSON.int64(d, "lastWriterTsMs", "last_writer_ts_ms"),
            writable: FFIJSON.bool(d, "writable") ?? true,
            isCloudSyncedPath: FFIJSON.bool(d, "isCloudSyncedPath", "is_cloud_synced_path") ?? false,
            xmpMode: FFIJSON.nonEmptyStr(d, "xmpMode", "xmp_mode"),
            sourceProvider: FFIJSON.nonEmptyStr(d, "sourceProvider", "source_provider")
        )
    }

    // MARK: - v0.9.0 Taxonomy Summary & Detail Parsers

    static func parseDomainCounts(from dict: [String: Any]?) -> [DomainStat] {
        guard let dict, let rawList = FFIJSON.dictArray(dict, "domainCounts", "domain_counts") else { return [] }
        return rawList.compactMap { entry in
            let domain = FFIJSON.uint8(entry, "code", "domain").flatMap(AssetDomain.init(rawValue:))
                ?? FFIJSON.str(entry, "key", "domain").flatMap(AssetDomain.init(wireKey:))
            guard let domain, domain != .unknown else { return nil }
            return DomainStat(domain: domain, count: FFIJSON.int(entry, "count") ?? 0)
        }
    }

    static func parseDomain(from detail: [String: Any]?, fallbackExt: String = "") -> AssetDomain {
        if let detail {
            if let code = FFIJSON.uint8(detail, "domainCode", "domain"),
               let d = AssetDomain(rawValue: code), d != .unknown { return d }
            if let key = FFIJSON.str(detail, "domain"),
               let d = AssetDomain(wireKey: key), d != .unknown { return d }
        }
        return AssetTaxonomy.domain(forExt: fallbackExt)
    }

    static func parseRepresentation(from detail: [String: Any]?) -> AssetRepresentation {
        guard let detail else { return .atomic }
        if let code = FFIJSON.uint8(detail, "representationCode", "representation"),
           let r = AssetRepresentation(rawValue: code) { return r }
        if let key = FFIJSON.str(detail, "representation"),
           let r = AssetRepresentation(wireKey: key) { return r }
        return .atomic
    }

    static func parseTraits(from detail: [String: Any]?) -> AssetTraits {
        guard let detail, let raw = detail["traitsBits"] ?? detail["traits_bits"] ?? detail["traits"] else { return [] }
        return AssetTraits.parse(from: raw)
    }

    static func parseCompoundKind(from detail: [String: Any]?) -> CompoundKind {
        guard let detail else { return .none }
        if let code = FFIJSON.uint8(detail, "compoundKindCode", "compoundKind", "compound_kind"),
           let ck = CompoundKind(rawValue: code) { return ck }
        if let key = FFIJSON.str(detail, "compoundKind", "compound_kind"),
           let ck = CompoundKind(wireKey: key) { return ck }
        return .none
    }

    static func parseMembers(from detail: [String: Any]?) -> [AssetMemberRecord] {
        (detail?["members"] as? [[String: Any]])?.compactMap(AssetMemberRecord.init(dict:)) ?? []
    }

    static func parsePayload(from detail: [String: Any]?) -> AssetPayloadRecord? {
        (detail?["payload"] as? [String: Any]).flatMap(AssetPayloadRecord.init(dict:))
    }

    static func parseDomainMeta(from detail: [String: Any]?) -> AssetDomainMetaRecord? {
        detail.flatMap { FFIJSON.dict($0, "domainMeta", "domain_meta") }.flatMap(AssetDomainMetaRecord.init(dict:))
    }

    static func parseLinks(from detail: [String: Any]?) -> [AssetLinkRecord] {
        (detail?["links"] as? [[String: Any]])?.compactMap(AssetLinkRecord.init(dict:)) ?? []
    }

    // MARK: - Item Accessors

    func itemMediaInfo(itemIdx: UInt32) -> (thumbMaxDim: UInt16, origMaxDim: UInt32, mtimeNs: Int64)? {
        var tDim: UInt16 = 0
        var oDim: UInt32 = 0
        var mtimeNs: Int64 = 0
        guard trove_item_media_info(ptr, itemIdx, &tDim, &oDim, &mtimeNs) else { return nil }
        return (tDim, oDim, mtimeNs)
    }

    func thumbPath(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_thumb_path(ptr, itemIdx)) }
    func originalPath(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_original_path(ptr, itemIdx)) }
    func itemId(itemIdx: UInt32) -> String? { FFIJSON.takeString(trove_item_id(ptr, itemIdx)) }
    func itemDetailDict(itemIdx: UInt32) -> [String: Any]? { FFIJSON.decodeDict(trove_item_detail_json(ptr, itemIdx)) }

    func itemBrief(itemIdx: UInt32) -> ItemBrief? {
        guard let str = FFIJSON.takeString(trove_item_brief_json(ptr, itemIdx)),
              let data = str.data(using: .utf8)
        else { return nil }
        return try? Self.briefDecoder.decode(ItemBrief.self, from: data)
    }

    static func parseExif(from detail: [String: Any]?) -> ItemExifInfo? {
        (detail?["exif"] as? [String: Any]).flatMap(ItemExifInfo.init(dict:))
    }

    static func parseAIMeta(from detail: [String: Any]?) -> ItemAIMetaInfo? {
        detail.flatMap { FFIJSON.dict($0, "aiMeta", "ai_meta") }.flatMap(ItemAIMetaInfo.init(dict:))
    }

    static func parsePrivacyFlags(from detail: [String: Any]?) -> ItemPrivacyFlags {
        guard let detail else { return [] }
        var combined: ItemPrivacyFlags = []
        if let raw = detail["privacyFlags"] ?? detail["privacy_flags"] {
            combined.formUnion(ItemPrivacyFlags.parse(from: raw))
        }
        if let privacyObj = detail["privacy"] {
            combined.formUnion(ItemPrivacyFlags.parse(from: privacyObj))
        }
        return combined
    }

    static func parseFolderPrivacyMap(from summary: [String: Any]?) -> [String: FolderPrivacyState] {
        guard let summary, let rawMap = FFIJSON.dict(summary, "folderPrivacy", "folder_privacy") else { return [:] }
        var out: [String: FolderPrivacyState] = [:]
        out.reserveCapacity(rawMap.count)
        for (fid, val) in rawMap {
            if let dict = val as? [String: Any] { out[fid] = FolderPrivacyState(dict: dict) }
        }
        return out
    }

    func itemExif(itemIdx: UInt32) -> ItemExifInfo? { Self.parseExif(from: itemDetailDict(itemIdx: itemIdx)) }
    func itemAIMeta(itemIdx: UInt32) -> ItemAIMetaInfo? { Self.parseAIMeta(from: itemDetailDict(itemIdx: itemIdx)) }

    func itemPrivacyFlags(itemIdx: UInt32) -> ItemPrivacyFlags {
        if let brief = itemBrief(itemIdx: itemIdx) { return brief.parsedPrivacyFlags }
        return Self.parsePrivacyFlags(from: itemDetailDict(itemIdx: itemIdx))
    }
}

// MARK: - Gemma Tokenizer Handle

final class TroveGemmaTokenizer: @unchecked Sendable {
    private let ptr: OpaquePointer

    init?(tokenizerJSONPath: String) {
        guard let raw = tokenizerJSONPath.withCString({ trove_gemma_tok_load($0) }) else { return nil }
        self.ptr = raw
    }

    deinit {
        trove_gemma_tok_free(ptr)
    }

    func encode(_ text: String, lowercase: Bool = true, maxLength: Int = 64) -> [Int32] {
        guard maxLength > 0 else { return [] }
        var buf = [Int32](repeating: 0, count: maxLength)
        let n = text.withCString { cStr in
            buf.withUnsafeMutableBufferPointer { outPtr in
                trove_gemma_tok_encode(ptr, cStr, lowercase, maxLength, outPtr.baseAddress)
            }
        }
        return n == maxLength ? buf : Array(buf.prefix(n))
    }
}

// MARK: - Eagle Migration Handle

final class TroveMigrateHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var ptr: OpaquePointer?

    convenience init?(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        options: MigrationStartOptions = MigrationStartOptions()
    ) {
        self.init(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            stateDir: stateDir,
            optionsDict: options.toJSONObject()
        )
    }

    init?(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        optionsDict: [String: Any]?
    ) {
        let effectiveStateDir = stateDir ?? TrovePaths.stateRoot().path
        let optsJSON = optionsDict.flatMap { FFIJSON.encode($0, context: "migrate.options") }
        let raw: OpaquePointer? = sourcePath.withCString { srcPtr in
            destinationPath.withCString { dstPtr in
                FFIJSON.withOptionalCString(effectiveStateDir) { statePtr in
                    FFIJSON.withOptionalCString(optsJSON) { optPtr in
                        trove_migrate_eagle_start(srcPtr, dstPtr, statePtr, optPtr)
                    }
                }
            }
        }
        guard let valid = raw else { return nil }
        self.ptr = valid
    }

    static func start(
        sourcePath: String,
        destinationPath: String,
        stateDir: String? = nil,
        options: MigrationStartOptions = MigrationStartOptions()
    ) -> TroveMigrateHandle? {
        TroveMigrateHandle(sourcePath: sourcePath, destinationPath: destinationPath, stateDir: stateDir, options: options)
    }

    deinit {
        let handleToFree: OpaquePointer? = lock.withLock {
            let p = ptr
            ptr = nil
            return p
        }
        if let handleToFree { trove_migrate_free(handleToFree) }
    }

    func pollDict() -> [String: Any]? {
        let raw: UnsafeMutablePointer<CChar>? = lock.withLock { ptr.flatMap(trove_migrate_poll_json) }
        return FFIJSON.decodeDict(raw)
    }

    func poll() -> MigrationPollSnapshot? {
        guard let top = pollDict() else { return nil }
        let d = FFIJSON.unwrapData(top)
        let rep = (d["report"] as? [String: Any]) ?? d

        func strVal(_ keys: String...) -> String? {
            for k in keys {
                if let s = d[k] as? String, !s.isEmpty { return s }
                if let s = rep[k] as? String, !s.isEmpty { return s }
            }
            return nil
        }
        func boolVal(_ keys: String...) -> Bool? {
            for k in keys {
                if let b = d[k] as? Bool { return b }
                if let b = rep[k] as? Bool { return b }
            }
            return nil
        }
        func intVal(_ keys: String...) -> Int {
            for k in keys {
                if let n = d[k] as? NSNumber { return n.intValue }
                if let n = rep[k] as? NSNumber { return n.intValue }
            }
            return 0
        }

        let phase = strVal("phase", "stage") ?? ""
        let rawStatus = strVal("status", "state") ?? ""
        let lowStatus = rawStatus.lowercased()
        let lowPhase = phase.lowercased()
        let errorMessage = strVal("errorMessage", "error_message", "error")
        let cancelled = boolVal("cancelled", "isCancelled", "is_cancelled") ?? (lowStatus == "cancelled" || lowPhase == "cancelled")
        let succeeded = boolVal("succeeded", "ok") ?? (lowStatus == "completed" || lowStatus == "success" || lowPhase == "completed")
        let isDone = boolVal("isDone", "is_done", "done", "finished")
            ?? (succeeded || cancelled || lowStatus == "failed" || lowStatus == "error" || lowPhase == "failed" || errorMessage != nil)
        let status = !rawStatus.isEmpty ? rawStatus : (cancelled ? "cancelled" : (succeeded ? "completed" : (isDone ? "failed" : "running")))

        return MigrationPollSnapshot(
            status: status,
            phase: phase,
            message: strVal("message", "phaseMessage", "phase_message", "detail") ?? errorMessage ?? phase,
            isDone: isDone,
            succeeded: succeeded,
            cancelled: cancelled,
            errorMessage: errorMessage,
            totalItems: intVal("totalItems", "total_items", "sourceItems", "source_items"),
            processedItems: intVal("processedItems", "processed_items", "migratedItems", "migrated_items"),
            clonedFiles: intVal("clonedFiles", "cloned_files"),
            copiedFiles: intVal("copiedFiles", "copied_files"),
            hardlinkedFiles: intVal("hardlinkedFiles", "hardlinked_files"),
            skippedFiles: intVal("skippedFiles", "skipped_files"),
            folderCount: intVal("folderCount", "folder_count", "folders"),
            tagCount: intVal("tagCount", "tag_count", "tags"),
            smartFolderCount: intVal("smartFolderCount", "smart_folder_count", "smartFolders", "smart_folders"),
            v7MetaMigrated: boolVal("v7MetaMigrated", "v7_meta_migrated") ?? false,
            ocrMigratedCount: intVal("ocrMigratedCount", "ocr_migrated_count"),
            aiCacheMigrated: boolVal("aiCacheMigrated", "ai_cache_migrated") ?? false,
            dstPath: strVal("dstPath", "dst_path", "destinationPath", "destination_path"),
            libraryId: strVal("libraryId", "library_id")
        )
    }

    func cancel() {
        lock.withLock {
            if let ptr { trove_migrate_cancel(ptr) }
        }
    }
}
