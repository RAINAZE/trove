import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - OCap Agent Proposal Models (Contract Aligned with `STATE_DIR/agent-sandbox/<lib>.sqlite`)

struct AgentProposalAssetState: Equatable, Sendable {
    let name: String?
    let star: Int?
    let triage: Int?
    let tags: [String]
    let folders: [String]

    static func parse(_ dict: [String: Any]?) -> AgentProposalAssetState {
        guard let dict else {
            return AgentProposalAssetState(name: nil, star: nil, triage: nil, tags: [], folders: [])
        }
        return AgentProposalAssetState(
            name: FFIJSON.str(dict, "name"),
            star: FFIJSON.int(dict, "star", "rating"),
            triage: FFIJSON.int(dict, "triage"),
            tags: FFIJSON.strArray(dict, "tags") ?? [],
            folders: FFIJSON.strArray(dict, "folders") ?? []
        )
    }
}

struct AgentProposalDiffItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let ext: String
    let before: AgentProposalAssetState
    let after: AgentProposalAssetState
    let changes: [String]

    var addedTags: [String] {
        let beforeSet = Set(before.tags)
        return after.tags.filter { !beforeSet.contains($0) }
    }

    var removedTags: [String] {
        let afterSet = Set(after.tags)
        return before.tags.filter { !afterSet.contains($0) }
    }

    var addedFolders: [String] {
        let beforeSet = Set(before.folders)
        return after.folders.filter { !beforeSet.contains($0) }
    }

    var removedFolders: [String] {
        let afterSet = Set(after.folders)
        return before.folders.filter { !afterSet.contains($0) }
    }

    var renamedFromTo: (String, String)? {
        guard let old = before.name, let new = after.name, !new.isEmpty, old != new else { return nil }
        return (old, new)
    }

    var starChangedFromTo: (Int, Int)? {
        guard let old = before.star, let new = after.star, old != new else { return nil }
        return (old, new)
    }

    var triageChangedFromTo: (Int, Int)? {
        guard let old = before.triage, let new = after.triage, old != new else { return nil }
        return (old, new)
    }

    static func parse(_ dict: [String: Any]) -> AgentProposalDiffItem? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id", "assetId", "asset_id") else { return nil }
        let name = FFIJSON.nonEmptyStr(dict, "name") ?? id
        let ext = (FFIJSON.str(dict, "ext") ?? "").lowercased()
        let before = AgentProposalAssetState.parse(FFIJSON.dict(dict, "before"))
        let after = AgentProposalAssetState.parse(FFIJSON.dict(dict, "after"))
        let changes = FFIJSON.strArray(dict, "changes") ?? []
        return AgentProposalDiffItem(
            id: id,
            name: name,
            ext: ext,
            before: before,
            after: after,
            changes: changes
        )
    }
}

struct AgentProposalOperation: Identifiable, Equatable, Sendable {
    var id: String { opId }
    let opId: String
    let kind: String
    let summary: String
    let assetIds: [String]
    let diffItems: [AgentProposalDiffItem]
    let moodboardName: String?

    var badgeCategory: String {
        let lower = kind.lowercased()
        if lower.contains("moodboard") || lower.contains("board") {
            return TroveL10n.t("agent.diff.kind.moodboard", fallback: "情绪板")
        }
        if lower.contains("rename") {
            return TroveL10n.t("agent.diff.kind.rename", fallback: "重命名")
        }
        if lower.contains("folder") || lower.contains("move") {
            return TroveL10n.t("agent.diff.kind.folder", fallback: "目录")
        }
        if lower.contains("tag") {
            return TroveL10n.t("agent.diff.kind.tag", fallback: "标签")
        }
        if lower.contains("star") || lower.contains("triage") || lower.contains("rate") {
            return TroveL10n.t("agent.diff.kind.cull", fallback: "评分审片")
        }
        return TroveL10n.t("agent.diff.kind.update", fallback: "元数据")
    }

    var badgeSymbol: String {
        let lower = kind.lowercased()
        if lower.contains("moodboard") || lower.contains("board") { return "rectangle.3.group" }
        if lower.contains("rename") { return "pencil" }
        if lower.contains("folder") || lower.contains("move") { return "folder" }
        if lower.contains("tag") { return "tag" }
        if lower.contains("star") || lower.contains("triage") { return "star" }
        return "slider.horizontal.3"
    }

    static func parse(_ dict: [String: Any], fallbackIndex: Int) -> AgentProposalOperation {
        let opId = FFIJSON.nonEmptyStr(dict, "opId", "op_id", "id") ?? "op_\(fallbackIndex)"
        let kind = FFIJSON.nonEmptyStr(dict, "kind", "action", "op") ?? "item.update"
        let summary = FFIJSON.nonEmptyStr(dict, "summary", "description") ?? kind
        let assetIds = FFIJSON.strArray(dict, "assetIds", "asset_ids", "ids") ?? []
        let rawDiffs = FFIJSON.dictArray(dict, "diffItems", "diff_items", "diffs") ?? []
        let diffItems = rawDiffs.compactMap(AgentProposalDiffItem.parse)
        let params = FFIJSON.dict(dict, "params")
        let mbName = params.flatMap { FFIJSON.nonEmptyStr($0, "boardName", "moodboardName", "name", "title") }
        return AgentProposalOperation(
            opId: opId,
            kind: kind,
            summary: summary,
            assetIds: assetIds,
            diffItems: diffItems,
            moodboardName: mbName
        )
    }
}

struct AgentProposalRecord: Identifiable, Equatable, Sendable {
    let id: String
    let libraryId: String
    let agentLabel: String
    let sessionId: String
    let capJti: String
    let status: String
    let summary: String
    let rationale: String
    let baseRev: Int64
    let createdAtMs: Int64
    let updatedAtMs: Int64
    let resolvedAtMs: Int64
    let feedback: String
    let undoSeq: Int64?
    let affectedAssetIds: [String]
    let contactSheetIds: [String]
    let ops: [AgentProposalOperation]
    let splittableOpIds: Set<String>

    func affectedIDs(for selected: Set<String>) -> Set<String> {
        var result = Set<String>()
        for op in ops where selected.contains(op.opId) {
            result.formUnion(op.assetIds)
            result.formUnion(op.diffItems.map(\.id))
        }
        return result
    }

    var isPending: Bool {
        status.lowercased() == "pending"
    }

    /// Up to 16 representative asset IDs for the 4x4 visual contact sheet.
    var contactSheetPreviewIds: [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        func appendUnique(_ list: [String]) {
            for aid in list where !aid.isEmpty && seen.insert(aid).inserted {
                ordered.append(aid)
                if ordered.count >= 16 { return }
            }
        }
        appendUnique(contactSheetIds)
        if ordered.count < 16 {
            appendUnique(affectedAssetIds)
        }
        if ordered.count < 16 {
            for op in ops {
                appendUnique(op.diffItems.map(\.id))
                if ordered.count >= 16 { break }
                appendUnique(op.assetIds)
                if ordered.count >= 16 { break }
            }
        }
        return ordered
    }

    var allDiffItemsByAssetId: [String: [AgentProposalDiffItem]] {
        var map: [String: [AgentProposalDiffItem]] = [:]
        for op in ops {
            for d in op.diffItems {
                map[d.id, default: []].append(d)
            }
        }
        return map
    }

    static func parse(_ dict: [String: Any]) -> AgentProposalRecord? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id", "proposalId", "proposal_id") else { return nil }
        let libraryId = FFIJSON.str(dict, "libraryId", "library_id") ?? ""
        let agentLabel = FFIJSON.nonEmptyStr(dict, "agentLabel", "agent_label", "agent") ?? "MCP Agent"
        let sessionId = FFIJSON.str(dict, "sessionId", "session_id") ?? ""
        let capJti = FFIJSON.str(dict, "capJti", "cap_jti") ?? ""
        let status = FFIJSON.nonEmptyStr(dict, "status") ?? "pending"
        let summary = FFIJSON.nonEmptyStr(dict, "summary", "title") ?? id
        let rationale = FFIJSON.str(dict, "rationale", "reason") ?? ""
        let baseRev = FFIJSON.int64(dict, "baseRev", "base_rev") ?? 0
        let created = FFIJSON.int64(dict, "createdAtMs", "created_at_ms") ?? 0
        let updated = FFIJSON.int64(dict, "updatedAtMs", "updated_at_ms") ?? created
        let resolved = FFIJSON.int64(dict, "resolvedAtMs", "resolved_at_ms") ?? 0
        let feedback = FFIJSON.str(dict, "feedback") ?? ""
        let undoSeq = FFIJSON.int64(dict, "undoSeq", "undo_seq")
        let affected = FFIJSON.strArray(dict, "affectedAssetIds", "affected_asset_ids") ?? []
        let sheetIds = FFIJSON.strArray(dict, "contactSheetIds", "contact_sheet_ids") ?? []
        let rawOps = FFIJSON.dictArray(dict, "ops", "operations") ?? []
        let ops = rawOps.enumerated().map { AgentProposalOperation.parse($0.element, fallbackIndex: $0.offset) }
        return AgentProposalRecord(
            id: id,
            libraryId: libraryId,
            agentLabel: agentLabel,
            sessionId: sessionId,
            capJti: capJti,
            status: status,
            summary: summary,
            rationale: rationale,
            baseRev: baseRev,
            createdAtMs: created,
            updatedAtMs: updated,
            resolvedAtMs: resolved,
            feedback: feedback,
            undoSeq: undoSeq,
            affectedAssetIds: affected,
            contactSheetIds: sheetIds,
            ops: ops,
            splittableOpIds: Set(FFIJSON.strArray(dict, "splittableOpIds") ?? [])
        )
    }
}

struct AgentLeaseRecord: Identifiable, Equatable, Sendable {
    var id: String { "\(scope):\(agentLabel)" }
    let scope: String
    let agentLabel: String
    let expiresAtMs: Int64

    static func parse(_ dict: [String: Any]) -> AgentLeaseRecord? {
        guard let scope = FFIJSON.nonEmptyStr(dict, "resourceKey", "resource_key", "scope", "target", "resource") else { return nil }
        let agent = FFIJSON.nonEmptyStr(dict, "agentLabel", "agent_label", "holder") ?? "Agent"
        let exp = FFIJSON.int64(dict, "expiresAtMs", "expires_at_ms") ?? 0
        return AgentLeaseRecord(scope: scope, agentLabel: agent, expiresAtMs: exp)
    }
}

// MARK: - Standalone ObservableObject Store (Zero New AppState @Published)

/// Lightweight standalone store polling/fetching OCap agent proposals from
/// `workflow_get("agent_proposals")` and committing atomic approvals/rejections via
/// `workflow_mutate("agent_proposal.{approve,reject}")`.
@MainActor
final class AgentProposalsStore: ObservableObject {
    static let shared = AgentProposalsStore()

    @Published private(set) var proposals: [AgentProposalRecord] = []
    @Published private(set) var leases: [AgentLeaseRecord] = []
    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var writeMode: String = "propose_only"
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isMutating: Bool = false
    @Published private(set) var lastError: String? = nil

    private var boundLibraryPath: String = ""
    private weak var boundAppState: AppState? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var pollTask: Task<Void, Never>? = nil
    private var sandboxWatchSources: [DispatchSourceFileSystemObject] = []
    private var sandboxDebounceWorkItem: DispatchWorkItem? = nil
    private var activeObserver: NSObjectProtocol? = nil
    private var lastSandboxSignature: String = ""

    init() {}

    deinit {
        for src in sandboxWatchSources {
            src.cancel()
        }
        sandboxDebounceWorkItem?.cancel()
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    /// Binds this per-window store to the active library, immediately fetches pending proposals,
    /// and attaches a zero-polling `DispatchSource` watcher on `STATE_DIR/agent-sandbox/` so
    /// external MCP 3.0 / UDS proposal writes light up the toolbar badge automatically.
    func bind(to appState: AppState) {
        stopWatching()
        boundAppState = appState
        boundLibraryPath = appState.libraryPath
        guard appState.libHandle != nil, !appState.libraryPath.isEmpty else {
            resetState()
            return
        }
        lastSandboxSignature = Self.computeSandboxDirectorySignature()
        reload(for: appState)
        attachSandboxWatchers()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExternalSandboxChangeIfNeeded()
            }
        }
    }

    func stopWatching() {
        stopPolling()
        loadTask?.cancel()
        loadTask = nil
        sandboxDebounceWorkItem?.cancel()
        sandboxDebounceWorkItem = nil
        for src in sandboxWatchSources {
            src.cancel()
        }
        sandboxWatchSources.removeAll()
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        boundAppState = nil
    }

    private func resetState() {
        if !proposals.isEmpty { proposals = [] }
        if !leases.isEmpty { leases = [] }
        if pendingCount != 0 { pendingCount = 0 }
        if isLoading { isLoading = false }
        lastError = nil
    }

    private func attachSandboxWatchers() {
        for src in sandboxWatchSources {
            src.cancel()
        }
        sandboxWatchSources.removeAll()

        let fm = FileManager.default
        let stateRoot = TrovePaths.stateRoot()
        let sandboxDir = stateRoot.appendingPathComponent("agent-sandbox", isDirectory: true)
        var watchURLs: [URL] = []

        if fm.fileExists(atPath: sandboxDir.path) {
            watchURLs.append(sandboxDir)
            if let children = try? fm.contentsOfDirectory(
                at: sandboxDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for child in children where child.lastPathComponent.contains(".sqlite") {
                    watchURLs.append(child)
                }
            }
        } else if fm.fileExists(atPath: stateRoot.path) {
            // Watch STATE_DIR parent until MCP creates `agent-sandbox/` for the first time.
            watchURLs.append(stateRoot)
        }

        let watchQueue = DispatchQueue(label: "com.trove.native.agent-sandbox-watch", qos: .utility)
        for url in watchURLs.prefix(12) {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .attrib],
                queue: watchQueue
            )
            src.setEventHandler { [weak self] in
                DispatchQueue.main.async {
                    self?.scheduleSandboxWatchReload()
                }
            }
            src.setCancelHandler {
                close(fd)
            }
            src.resume()
            sandboxWatchSources.append(src)
        }
    }

    private func scheduleSandboxWatchReload() {
        sandboxDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleExternalSandboxChangeIfNeeded()
        }
        sandboxDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: item)
    }

    private func handleExternalSandboxChangeIfNeeded() {
        guard let appState = boundAppState,
              appState.libHandle != nil,
              appState.libraryPath == boundLibraryPath
        else { return }
        let sig = Self.computeSandboxDirectorySignature()
        guard sig != lastSandboxSignature else { return }
        lastSandboxSignature = sig
        attachSandboxWatchers()
        if !isMutating {
            reload(for: appState)
        }
    }

    private static func computeSandboxDirectorySignature() -> String {
        let fm = FileManager.default
        let sandboxDir = TrovePaths.stateRoot().appendingPathComponent("agent-sandbox", isDirectory: true)
        guard let children = try? fm.contentsOfDirectory(
            at: sandboxDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ""
        }
        return children
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                let size = vals?.fileSize ?? 0
                return "\(url.lastPathComponent):\(size):\(mtime)"
            }
            .joined(separator: "|")
    }

    var pendingProposals: [AgentProposalRecord] {
        proposals.filter(\.isPending)
    }

    func reload(for appState: AppState, includeResolved: Bool = false) {
        let libPath = appState.libraryPath
        boundLibraryPath = libPath
        guard let lib = appState.libHandle, !PrivacyVaultController.shared.isPrivacyShieldActive else {
            proposals = []
            leases = []
            pendingCount = 0
            isLoading = false
            return
        }

        loadTask?.cancel()
        isLoading = true
        lastError = nil
        let section = includeResolved ? "agent_proposals:all" : "agent_proposals:pending"

        loadTask = Task.detached(priority: .userInitiated) {
            let raw = lib.workflowGet(section: section)
            guard !Task.isCancelled else { return }
            let parsed = Self.parseProposalsResponse(raw)
            await MainActor.run {
                guard self.boundLibraryPath == libPath, appState.libHandle === lib else { return }
                self.isLoading = false
                if let parsed {
                    self.proposals = parsed.proposals
                    self.leases = parsed.leases
                    self.pendingCount = parsed.pendingCount
                    self.writeMode = parsed.writeMode
                    self.lastError = nil
                } else {
                    self.proposals = []
                    self.leases = []
                    self.pendingCount = 0
                }
            }
        }
    }

    /// Starts calm background polling while the review sheet is open (automatically cancelled on disappear).
    func startPolling(for appState: AppState, intervalSeconds: TimeInterval = 4.0) {
        stopPolling()
        let clamped = max(2.0, intervalSeconds)
        pollTask = Task { @MainActor [weak self, weak appState] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                guard !Task.isCancelled, let self, let appState else { break }
                if !self.isMutating {
                    self.reload(for: appState)
                }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    @discardableResult
    func approve(
        proposal: AgentProposalRecord,
        selectedOpIds: Set<String>?,
        feedback: String,
        appState: AppState
    ) async -> Bool {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        guard let lib = appState.libHandle else { return false }

        isMutating = true
        lastError = nil
        defer { isMutating = false }

        var payload: [String: Any] = [
            "proposalId": proposal.id,
            "id": proposal.id,
        ]
        let selected = selectedOpIds ?? Set(proposal.ops.map(\.opId))
        let ordered = proposal.ops.map(\.opId).filter { selected.contains($0) }
        guard !ordered.isEmpty, ordered.count == selected.count, proposal.isPending,
              proposals.contains(proposal), boundLibraryPath == appState.libraryPath else {
            lastError = TroveL10n.t("organize.stale_proposal", fallback: "提案或审批范围已变化，请刷新后核对。")
            return false
        }
        if !appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey).isEmpty,
           proposal.affectedIDs(for: selected).contains(where: { appState.isItemHiddenInLockedVault(itemId: $0) }) {
            lastError = TroveL10n.t("organize.hidden", fallback: "选区包含已锁定的素材，请重新选择。")
            return false
        }
        payload["opIds"] = ordered
        let cleanFeedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanFeedback.isEmpty {
            payload["feedback"] = cleanFeedback
        }

        let wq = appState.writeQueue
        let res: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                cont.resume(returning: lib.workflowMutate(op: "agent_proposal.approve", payload: payload))
            }
        }

        guard lib === appState.libHandle else { return false }
        guard let res, FFIJSON.isSuccess(res) else {
            let errMsg = (res?["error"] as? String)
                ?? (res?["message"] as? String)
                ?? TroveL10n.t("agent.proposals.err.approve_failed", fallback: "批准提案失败，请刷新后重试")
            lastError = errMsg
            appState.showToast(errMsg, severity: .warning)
            return false
        }

        let data = FFIJSON.unwrapData(res)
        let appliedOps = FFIJSON.int(data, "appliedOps", "applied_ops") ?? ordered.count
        appState.reloadLibrary()
        reload(for: appState)
        appState.showToast(
            TroveL10n.f(
                "agent.proposals.toast.approved",
                fallback: "已批准并应用 %lld 项变更（按 ⌘Z 可整批撤销）",
                appliedOps
            ),
            severity: .success
        )
        return true
    }

    @discardableResult
    func reject(
        proposal: AgentProposalRecord,
        feedback: String,
        appState: AppState
    ) async -> Bool {
        guard let lib = appState.libHandle else { return false }

        isMutating = true
        lastError = nil
        defer { isMutating = false }

        var payload: [String: Any] = [
            "proposalId": proposal.id,
            "id": proposal.id,
        ]
        let cleanFeedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanFeedback.isEmpty {
            payload["feedback"] = cleanFeedback
        }

        let wq = appState.writeQueue
        let res: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                cont.resume(returning: lib.workflowMutate(op: "agent_proposal.reject", payload: payload))
            }
        }

        guard lib === appState.libHandle else { return false }
        guard let res, FFIJSON.isSuccess(res) else {
            let errMsg = (res?["error"] as? String)
                ?? (res?["message"] as? String)
                ?? TroveL10n.t("agent.proposals.err.reject_failed", fallback: "驳回提案失败，请稍后重试")
            lastError = errMsg
            appState.showToast(errMsg, severity: .warning)
            return false
        }

        reload(for: appState)
        appState.showToast(
            TroveL10n.t("agent.proposals.toast.rejected", fallback: "已驳回代理提案，未改动资源库"),
            severity: .info
        )
        return true
    }

    func split(proposal: AgentProposalRecord, opId: String, appState: AppState) async -> String? {
        guard let lib = appState.libHandle, proposals.contains(proposal),
              !isMutating, proposal.splittableOpIds.contains(opId) else { return nil }
        isMutating = true
        defer { isMutating = false }
        let response: [String: Any]? = await withCheckedContinuation { continuation in
            appState.writeQueue.async {
                let payload = ["proposalId": proposal.id, "opId": opId]
                continuation.resume(returning: lib.workflowMutate(op: "agent_proposal.split", payload: payload))
            }
        }
        guard appState.libHandle === lib else { return nil }
        guard let response, FFIJSON.isSuccess(response),
              let id = FFIJSON.unwrapData(response)["proposalId"] as? String else {
            lastError = response?["message"] as? String ?? TroveL10n.t("organize.stale_proposal", fallback: "提案或审批范围已变化，请刷新后核对。")
            return nil
        }
        reload(for: appState)
        return id
    }

    private nonisolated static func parseProposalsResponse(
        _ raw: [String: Any]?
    ) -> (proposals: [AgentProposalRecord], leases: [AgentLeaseRecord], pendingCount: Int, writeMode: String)? {
        guard let raw, FFIJSON.isSuccess(raw) else { return nil }
        let data = FFIJSON.unwrapData(raw)
        let rawProposals = FFIJSON.dictArray(data, "proposals", "items") ?? []
        let parsedProposals = rawProposals.compactMap(AgentProposalRecord.parse)
            .sorted { $0.createdAtMs > $1.createdAtMs }
        let rawLeases = FFIJSON.dictArray(data, "leases") ?? []
        let parsedLeases = rawLeases.compactMap(AgentLeaseRecord.parse)
        let pendingCount = FFIJSON.int(data, "pendingCount", "pending_count")
            ?? parsedProposals.filter(\.isPending).count
        let writeMode = FFIJSON.nonEmptyStr(data, "writeMode", "write_mode") ?? "propose_only"
        return (parsedProposals, parsedLeases, pendingCount, writeMode)
    }
}

// MARK: - 120 Hz Async Contact Sheet Thumbnail Tile (Zero Sync Disk I/O, Zero AnyView)

private struct AgentProposalContactTileView: View {
    let assetId: String
    let isSelected: Bool
    let badgeText: String?
    let badgeTint: Color
    let appState: AppState
    let onSelect: () -> Void

    @ViewState private var image: NSImage? = nil
    @ViewState private var displayName: String = ""

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.28))

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                        .clipped()
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text(displayName.isEmpty ? assetId : displayName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 6)
                    }
                }

                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial, in: Capsule())
                        .padding(6)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.45),
                        lineWidth: isSelected ? 2 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .help(displayName.isEmpty ? assetId : displayName)
        .accessibilityLabel(displayName.isEmpty ? assetId : displayName)
        .task(id: assetId) {
            await loadPreview()
        }
    }

    @MainActor
    private func loadPreview() async {
        guard let lib = appState.libHandle,
              let idx = appState.itemIndex(forItemId: assetId)
        else { return }
        if appState.isItemHiddenInLockedVault(itemIdx: idx) { return }
        if let brief = lib.itemBrief(itemIdx: idx) {
            displayName = brief.name
        }
        let candidatePath = lib.thumbPath(itemIdx: idx) ?? lib.originalPath(itemIdx: idx)
        if let loaded = await AsyncThumbnailCache.shared.loadThumbnail(
            itemId: assetId,
            path: candidatePath,
            maxPixel: 256,
            fallbackToFileIcon: true
        ) {
            image = loaded
        }
    }
}

// MARK: - Main 4x4 Visual Diff Approval Sheet (`AgentProposalDiffSheet`)

/// Native macOS 15–27 3-zone visual approval sheet for OCap Agent proposals.
/// Displays a 4×4 contact sheet alongside structured Before/After diff badges so the creator
/// can scan and approve (synthesizing a single `⌘Z`-undoable transaction) or reject in 3 seconds.
struct AgentProposalDiffSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var store: AgentProposalsStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewState private var selectedProposalId: String? = nil
    @ViewState private var focusedAssetId: String? = nil
    @ViewState private var selectedOpIdsByProposal: [String: Set<String>] = [:]
    @ViewState private var expandedOpIds: Set<String> = []
    @ViewState private var filterDiffsToFocusedAsset: Bool = false
    @ViewState private var feedbackDraft: String = ""
    @ViewState private var splitting: AgentProposalOperation?


    @MainActor
    init(appState: AppState, store: AgentProposalsStore? = nil) {
        self.appState = appState
        self._store = ObservedObject(wrappedValue: store ?? appState.agentProposals)
    }

    private var pendingList: [AgentProposalRecord] {
        store.pendingProposals
    }

    private var activeProposal: AgentProposalRecord? {
        if let sid = selectedProposalId, let match = pendingList.first(where: { $0.id == sid }) {
            return match
        }
        return pendingList.first
    }

    private var activeSelectedOpIds: Set<String> {
        guard let prop = activeProposal else { return [] }
        if let explicit = selectedOpIdsByProposal[prop.id] {
            return explicit.intersection(prop.ops.map(\.opId))
        }
        return Set(prop.ops.map(\.opId))
    }

    private var canApproveActive: Bool {
        guard let prop = activeProposal, !store.isMutating, appState.isWritable else { return false }
        return !activeSelectedOpIds.isEmpty && !prop.ops.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentBody
            Divider()
            footerBar
        }
        .frame(minWidth: 740, idealWidth: 900, maxWidth: 1120, minHeight: 520, idealHeight: 640, maxHeight: 820)
        .onAppear {
            store.reload(for: appState)
            store.startPolling(for: appState)
        }
        .onDisappear {
            store.stopPolling()
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            selectedProposalId = nil
            focusedAssetId = nil
            selectedOpIdsByProposal = [:]
            feedbackDraft = ""
            store.reload(for: appState)
        }
        .alert(TroveL10n.t("organize.split", fallback: "按素材拆分并生成新提案"), isPresented: Binding(
            get: { splitting != nil }, set: { if !$0 { splitting = nil } }
        ), presenting: splitting) { op in
            Button(TroveL10n.t("organize.regenerate", fallback: "生成新提案")) {
                guard let proposal = activeProposal else { return }
                Task { @MainActor in
                    if let id = await store.split(proposal: proposal, opId: op.opId, appState: appState) {
                        selectedOpIdsByProposal[id] = []
                        selectedProposalId = id
                        focusedAssetId = nil
                        expandedOpIds = []
                    }
                }
            }
            Button(TroveL10n.t("organize.cancel", fallback: "取消"), role: .cancel) {}
        } message: { op in
            Text(TroveL10n.f("organize.split_explain", fallback: "这条操作将按 %lld 项素材拆分，其他操作保留。原提案将归档，新提案默认不勾选。此次不会写入素材。", op.assetIds.count))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("agent.proposals.sheet.a11y", fallback: "代理变更提案审批"))
    }

    // MARK: - Sticky Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("agent.proposals.title", fallback: "代理变更提案"))
                        .font(.title3.weight(.semibold))

                    if store.pendingCount > 0 {
                        Text(TroveL10n.f("agent.proposals.pending_badge", fallback: "%lld 项待审", store.pendingCount))
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                }

                Text(TroveL10n.t(
                    "agent.proposals.subtitle",
                    fallback: "默认仅提案不直写；批准后合并为单条事务，可按 ⌘Z 整批撤销。"
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            if store.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(TroveL10n.t("agent.proposals.loading", fallback: "正在刷新提案队列"))
            }

            Button {
                store.reload(for: appState)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isLoading || store.isMutating)
            .help(TroveL10n.t("agent.proposals.refresh_help", fallback: "刷新待审提案列表"))
            .accessibilityLabel(TroveL10n.t("agent.proposals.refresh_a11y", fallback: "刷新提案"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Content Body

    @ViewBuilder
    private var contentBody: some View {
        if !appState.isWritable {
            readOnlyBanner
        }

        if pendingList.isEmpty {
            emptyProposalsState
        } else if let proposal = activeProposal {
            VStack(spacing: 0) {
                if pendingList.count > 1 {
                    proposalTabStrip
                    Divider()
                }
                HSplitView {
                    leftContactSheetPane(for: proposal)
                        .frame(minWidth: 320, idealWidth: 420)
                    rightDiffInspectorPane(for: proposal)
                        .frame(minWidth: 360, idealWidth: 460)
                }
            }
        }
    }

    private var readOnlyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            Text(appState.readOnlyReasonMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }

    private var emptyProposalsState: some View {
        TroveEmptyStateView {
            Label(
                TroveL10n.t("agent.proposals.empty.title", fallback: "当前没有待审提案"),
                systemImage: "checkmark.shield"
            )
        } description: {
            Text(TroveL10n.t(
                "agent.proposals.empty.desc",
                fallback: "当外部 AI 代理提交打标、归类、重命名或情绪板排板建议时，会以 4×4 视觉对比板呈现在此。"
            ))
        } actions: {
            Button(TroveL10n.t("agent.proposals.refresh", fallback: "重新检查")) {
                store.reload(for: appState)
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var proposalTabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingList) { prop in
                    let isCurrent = prop.id == activeProposal?.id
                    Button {
                        selectedProposalId = prop.id
                        focusedAssetId = nil
                        feedbackDraft = ""
                        expandedOpIds = []
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption)
                                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                            Text(prop.agentLabel)
                                .font(.callout.weight(isCurrent ? .semibold : .regular))
                                .lineLimit(1)
                            Text(TroveL10n.f("organize.approval_scope", fallback: "%1$lld 条操作 · %2$lld 项素材", prop.ops.count, Set(prop.affectedAssetIds).count))
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.16), in: Capsule())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    isCurrent ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor).opacity(0.5),
                                    lineWidth: 0.75
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Left Pane: 4×4 Visual Contact Sheet

    private func leftContactSheetPane(for proposal: AgentProposalRecord) -> some View {
        let previewIds = proposal.contactSheetPreviewIds
        let diffMap = proposal.allDiffItemsByAssetId
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("agent.proposals.contact_sheet.title", fallback: "4×4 视觉接触表"))
                        .font(.headline)
                    Spacer()
                    Text(
                        TroveL10n.f(
                            "agent.proposals.contact_sheet.count",
                            fallback: "展示 %lld / 涉及 %lld 项",
                            previewIds.count,
                            max(proposal.affectedAssetIds.count, previewIds.count)
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }

                if previewIds.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            TroveL10n.t("agent.proposals.no_preview_assets", fallback: "此提案为纯结构变更（如新建目录或情绪板），无对应缩略图"),
                            systemImage: "square.stack.3d.up"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                } else {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(previewIds, id: \.self) { aid in
                            let diffs = diffMap[aid] ?? []
                            let badge = compactBadge(for: diffs)
                            AgentProposalContactTileView(
                                assetId: aid,
                                isSelected: focusedAssetId == aid,
                                badgeText: badge.text,
                                badgeTint: badge.tint,
                                appState: appState,
                                onSelect: {
                                    focusedAssetId = (focusedAssetId == aid) ? nil : aid
                                }
                            )
                        }
                    }
                }

                if let focused = focusedAssetId {
                    focusedAssetQuickBar(assetId: focused, diffs: diffMap[focused] ?? [])
                }

                if !store.leases.isEmpty {
                    activeLeasesFootnote
                }
            }
            .padding(16)
        }
    }

    private func compactBadge(for diffs: [AgentProposalDiffItem]) -> (text: String?, tint: Color) {
        guard let first = diffs.first else { return (nil, .accentColor) }
        if first.renamedFromTo != nil {
            return (TroveL10n.t("agent.diff.badge.rename", fallback: "改名"), .accentColor)
        }
        if !first.addedTags.isEmpty {
            return ("+\(first.addedTags.count) \(TroveL10n.t("agent.diff.badge.tag", fallback: "标签"))", .accentColor)
        }
        if !first.addedFolders.isEmpty || !first.removedFolders.isEmpty {
            return (TroveL10n.t("agent.diff.badge.folder", fallback: "归类"), .accentColor)
        }
        if first.starChangedFromTo != nil || first.triageChangedFromTo != nil {
            return (TroveL10n.t("agent.diff.badge.cull", fallback: "审片"), .accentColor)
        }
        if let firstChange = first.changes.first {
            return (firstChange, .accentColor)
        }
        return (nil, .accentColor)
    }

    private func focusedAssetQuickBar(assetId: String, diffs: [AgentProposalDiffItem]) -> some View {
        let title = diffs.first?.name ?? assetId
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let first = diffs.first, !first.changes.isEmpty {
                    Text(first.changes.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button {
                appState.revealAndSelectItem(itemId: assetId)
            } label: {
                Label(TroveL10n.t("agent.proposals.reveal_asset", fallback: "定位素材"), systemImage: "eye")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private var activeLeasesFootnote: some View {
        Label(
            TroveL10n.f(
                "agent.proposals.leases_hint",
                fallback: "活跃代理软租约：%lld 项（你的手动编辑始终优先并立即生效）",
                store.leases.count
            ),
            systemImage: "clock.badge.checkmark"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.top, 4)
    }

    // MARK: - Right Pane: Before / After Diffs & Selective Approval

    private func rightDiffInspectorPane(for proposal: AgentProposalRecord) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    proposalSummaryCard(for: proposal)

                    HStack(spacing: 8) {
                        Text(TroveL10n.t("agent.proposals.ops.header", fallback: "变更清单（Before → After）"))
                            .font(.headline)

                        if focusedAssetId != nil {
                            Button {
                                filterDiffsToFocusedAsset.toggle()
                            } label: {
                                Label(
                                    TroveL10n.t("organize.filter_preview", fallback: "仅筛选预览"),
                                    systemImage: filterDiffsToFocusedAsset ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                                )
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(filterDiffsToFocusedAsset ? Color.white : Color.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    filterDiffsToFocusedAsset ? Color.accentColor : Color.accentColor.opacity(0.14),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer()
                        if proposal.ops.count > 1 {
                            let allSelected = activeSelectedOpIds.count == proposal.ops.count
                            Button(
                                allSelected
                                    ? TroveL10n.t("agent.proposals.ops.deselect_all", fallback: "取消全选")
                                    : TroveL10n.t("agent.proposals.ops.select_all", fallback: "全选")
                            ) {
                                if allSelected {
                                    selectedOpIdsByProposal[proposal.id] = []
                                } else {
                                    selectedOpIdsByProposal[proposal.id] = Set(proposal.ops.map(\.opId))
                                }
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }
                    }

                    if filterDiffsToFocusedAsset {
                        Text(TroveL10n.t("organize.preview_only", fallback: "聚焦只筛选预览，不改变审批范围。勾选一条操作会批准该操作涉及的全部素材。"))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(proposal.ops) { op in
                            operationDiffCard(op: op, proposal: proposal)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("agent.proposals.feedback.label", fallback: "给代理的审美或规则反馈（可选）"))
                            .font(.callout.weight(.medium))
                        TextField(
                            TroveL10n.t("agent.proposals.feedback.placeholder", fallback: "例如：保留原始文件名，仅追加色彩标签"),
                            text: $feedbackDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.regular)
                        .accessibilityLabel(TroveL10n.t("agent.proposals.feedback.a11y", fallback: "审批反馈意见"))
                    }

                    if let err = store.lastError, !err.isEmpty {
                        Label(err, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
                .padding(16)
            }
            .troveOnChange(of: focusedAssetId) { _, nextAssetId in
                guard let aid = nextAssetId else {
                    filterDiffsToFocusedAsset = false
                    return
                }
                for op in proposal.ops {
                    if let idx = op.diffItems.firstIndex(where: { $0.id == aid }) {
                        if idx >= 8 {
                            expandedOpIds.insert(op.opId)
                        }
                        let targetRowId = "\(op.opId)::\(aid)"
                        DispatchQueue.main.async {
                            troveWithAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(targetRowId, anchor: .center)
                            }
                        }
                        break
                    }
                }
            }
        }
    }

    private func proposalSummaryCard(for proposal: AgentProposalRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(proposal.agentLabel, systemImage: "cpu")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                if proposal.createdAtMs > 0 {
                    Text(Date(timeIntervalSince1970: Double(proposal.createdAtMs) / 1000.0), style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Text(proposal.summary)
                .font(.headline)

            if !proposal.rationale.isEmpty {
                Text(proposal.rationale)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius)
    }

    private func operationDiffCard(op: AgentProposalOperation, proposal: AgentProposalRecord) -> some View {
        let proposalId = proposal.id
        let isChecked = Binding<Bool>(
            get: { activeSelectedOpIds.contains(op.opId) },
            set: { newValue in
                var current = activeSelectedOpIds
                if newValue {
                    current.insert(op.opId)
                } else {
                    current.remove(op.opId)
                }
                selectedOpIdsByProposal[proposalId] = current
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Toggle(isOn: isChecked) {
                    HStack(spacing: 6) {
                        Label(op.badgeCategory, systemImage: op.badgeSymbol)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)

                        Text(op.summary)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                    }
                }
                .toggleStyle(.checkbox)

                Spacer(minLength: 4)

                Text(TroveL10n.f("agent.proposals.ops.item_count", fallback: "%lld 项", max(op.diffItems.count, op.assetIds.count)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if op.assetIds.count > 1 {
                if proposal.splittableOpIds.contains(op.opId) {
                    Button(TroveL10n.t("organize.split", fallback: "按素材拆分并生成新提案")) { splitting = op }
                        .buttonStyle(.link).controlSize(.small).disabled(store.isMutating || !appState.isWritable)
                } else {
                    Text(TroveL10n.t("organize.unsplit", fallback: "此操作需整体审批，无法按素材拆分。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !op.diffItems.isEmpty && op.diffItems.count < op.assetIds.count {
                    Text(TroveL10n.f("organize.limited", fallback: "提案仅提供前 %1$lld 项的差异，审批将涉及全部 %2$lld 项。", op.diffItems.count, op.assetIds.count))
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            if let mbName = op.moodboardName, !mbName.isEmpty {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("agent.diff.moodboard_target", fallback: "目标情绪板"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(mbName)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
            }

            if !op.diffItems.isEmpty {
                let filteredDiffs: [AgentProposalDiffItem] = {
                    if filterDiffsToFocusedAsset, let aid = focusedAssetId {
                        return op.diffItems.filter { $0.id == aid }
                    }
                    return op.diffItems
                }()
                let isExpanded = expandedOpIds.contains(op.opId) || filterDiffsToFocusedAsset
                let visibleDiffs = isExpanded ? filteredDiffs : Array(filteredDiffs.prefix(8))

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visibleDiffs) { diff in
                        diffItemRow(diff)
                            .id("\(op.opId)::\(diff.id)")
                    }
                    if !filterDiffsToFocusedAsset && filteredDiffs.count > 8 {
                        Button {
                            if isExpanded {
                                expandedOpIds.remove(op.opId)
                            } else {
                                expandedOpIds.insert(op.opId)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                Text(
                                    isExpanded
                                        ? TroveL10n.t("agent.proposals.ops.collapse_items", fallback: "收起明细")
                                        : TroveL10n.f(
                                            "agent.proposals.ops.expand_all_items",
                                            fallback: "展开全部 %lld 项变更（其余 %lld 项）",
                                            filteredDiffs.count,
                                            filteredDiffs.count - 8
                                        )
                                )
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .monospacedDigit()
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private func diffItemRow(_ diff: AgentProposalDiffItem) -> some View {
        let isFocused = (focusedAssetId == diff.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(diff.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !diff.ext.isEmpty {
                    Text(diff.ext.uppercased())
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            // Rename Before -> After
            if let (oldName, newName) = diff.renamedFromTo {
                HStack(spacing: 4) {
                    diffPill(oldName, tint: .red, strikethrough: true)
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    diffPill(newName, tint: .green, strikethrough: false)
                }
            }

            // Tags +Added / -Removed
            if !diff.addedTags.isEmpty || !diff.removedTags.isEmpty {
                HStack(spacing: 4) {
                    ForEach(diff.removedTags.prefix(4), id: \.self) { t in
                        diffPill("-\(t)", tint: .red, strikethrough: true)
                    }
                    ForEach(diff.addedTags.prefix(6), id: \.self) { t in
                        diffPill("+\(t)", tint: .green, strikethrough: false)
                    }
                }
            }

            // Folders +Added / -Removed
            if !diff.addedFolders.isEmpty || !diff.removedFolders.isEmpty {
                HStack(spacing: 4) {
                    ForEach(diff.removedFolders.prefix(3), id: \.self) { fid in
                        let fname = appState.summary.folderById[fid]?.name ?? fid
                        diffPill("-\(fname)", tint: .red, strikethrough: true)
                    }
                    ForEach(diff.addedFolders.prefix(4), id: \.self) { fid in
                        let fname = appState.summary.folderById[fid]?.name ?? fid
                        diffPill("→ \(fname)", tint: .green, strikethrough: false)
                    }
                }
            }

            // Star / Triage
            if let (oldStar, newStar) = diff.starChangedFromTo {
                HStack(spacing: 4) {
                    diffPill("\(oldStar)★", tint: .secondary, strikethrough: false)
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    diffPill("\(newStar)★", tint: .green, strikethrough: false)
                }
            }

            if let (oldTri, newTri) = diff.triageChangedFromTo {
                let triLabel: (Int) -> (String, Color) = { raw in
                    switch raw {
                    case 1: return (TroveL10n.t("agent.proposals.triage.pick", fallback: "精选"), .green)
                    case 2: return (TroveL10n.t("agent.proposals.triage.reject", fallback: "淘汰"), .red)
                    default: return (TroveL10n.t("agent.proposals.triage.none", fallback: "未标记"), .secondary)
                    }
                }
                let beforeT = triLabel(oldTri)
                let afterT = triLabel(newTri)
                HStack(spacing: 4) {
                    diffPill(beforeT.0, tint: beforeT.1, strikethrough: true)
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    diffPill(afterT.0, tint: afterT.1, strikethrough: false)
                }
            }

            if diff.renamedFromTo == nil && diff.addedTags.isEmpty && diff.removedTags.isEmpty
                && diff.addedFolders.isEmpty && diff.removedFolders.isEmpty
                && diff.starChangedFromTo == nil && diff.triageChangedFromTo == nil && !diff.changes.isEmpty
            {
                Text(diff.changes.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isFocused ? Color.accentColor.opacity(0.12) : Color.clear)
        )
    }

    private func diffPill(_ text: String, tint: Color, strikethrough: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .strikethrough(strikethrough)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(contrast == .increased ? 0.24 : 0.14), in: Capsule())
            .foregroundStyle(tint)
    }

    // MARK: - Sticky Footer (macOS Native Button Order)

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let prop = activeProposal {
                Button {
                    Task { @MainActor in
                        let ok = await store.reject(proposal: prop, feedback: feedbackDraft, appState: appState)
                        if ok {
                            feedbackDraft = ""
                            focusedAssetId = nil
                        }
                    }
                } label: {
                    Label(TroveL10n.t("agent.proposals.btn.reject", fallback: "驳回提案"), systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .disabled(store.isMutating)
                .help(TroveL10n.t("agent.proposals.btn.reject_help", fallback: "驳回当前提案并回传反馈，绝不改动资源库"))
            }

            Spacer()

            Button(TroveL10n.t("common.close", fallback: "关闭"), role: .cancel) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            if let prop = activeProposal {
                approvePrimaryButton(for: prop)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func approvePrimaryButton(for proposal: AgentProposalRecord) -> some View {
        let selection = activeSelectedOpIds
        let assets = proposal.affectedIDs(for: selection)
        let title = TroveL10n.f("organize.approve_scope", fallback: "批准 %1$lld 条操作 · %2$lld 项素材", selection.count, assets.count)
        let btn = Button(title) {
            Task { @MainActor in
                let ok = await store.approve(
                    proposal: proposal,
                    selectedOpIds: selection,
                    feedback: feedbackDraft,
                    appState: appState
                )
                if ok {
                    feedbackDraft = ""
                    focusedAssetId = nil
                }
            }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!canApproveActive)
        .help(appState.isWritable
            ? TroveL10n.t("agent.proposals.btn.approve_help", fallback: "合并为单条原子事务写入资源库，随时可按 ⌘Z 撤销")
            : appState.readOnlyReasonMessage)

        if #available(macOS 26.0, *) {
            btn.buttonStyle(.glassProminent)
        } else {
            btn.buttonStyle(.borderedProminent)
        }
    }
}
