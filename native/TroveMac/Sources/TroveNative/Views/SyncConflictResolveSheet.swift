import AppKit
import Foundation
import SwiftUI

// MARK: - Unified Cloud Sync Conflict Inspection & Safe Recovery Sheet
// Unifies Rust sibling conflict files (`*sync-conflict*`, `catalog 2.sqlite`, etc.)
// AND native macOS iCloud `NSFileVersion` conflicts (`appState.inspectUnifiedConflicts()` / `resolveUnifiedConflicts()`).

private enum UnifiedSyncConflictStrategy: String, CaseIterable, Identifiable {
    case mergeLatest = "merge_latest"
    case keepPrimary = "keep_primary"
    case keepConflict = "keep_conflict"
    case keepBoth = "keep_both"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mergeLatest: return TroveL10n.t("sync.conflict.strategy.merge_latest.title", fallback: "智能合并最新更改（推荐）")
        case .keepPrimary: return TroveL10n.t("sync.conflict.strategy.keep_primary.title", fallback: "保留本机当前版本")
        case .keepConflict: return TroveL10n.t("sync.conflict.strategy.keep_conflict.title", fallback: "采用云端 / 冲突版本")
        case .keepBoth: return TroveL10n.t("sync.conflict.strategy.keep_both.title", fallback: "保留两者并归档备份")
        }
    }

    var subtitle: String {
        switch self {
        case .mergeLatest:
            return TroveL10n.t("sync.conflict.strategy.merge_latest.sub", fallback: "按条目修改时间戳合并主库与冲突副本的新增及更新记录（含评分、标签与元数据），原始副本全部安全归档至库外。")
        case .keepPrimary:
            return TroveL10n.t("sync.conflict.strategy.keep_primary.sub", fallback: "保留本机当前主索引，将所有冲突副本移入库外备份区并标记云端冲突已解决。")
        case .keepConflict:
            return TroveL10n.t("sync.conflict.strategy.keep_conflict.sub", fallback: "以选中的云端或冲突副本替换当前主库，原主库将先完整备份至库外归档区，不会丢失数据。")
        case .keepBoth:
            return TroveL10n.t("sync.conflict.strategy.keep_both.sub", fallback: "保留本机主库，同时将冲突版本完整导出为独立备份并在 Finder 中定位供人工比对，随后解除只读保护。")
        }
    }

    var badgeText: String? {
        switch self {
        case .mergeLatest: return TroveL10n.t("sync.conflict.strategy.merge_latest.badge", fallback: "推荐 · 无损")
        case .keepBoth: return TroveL10n.t("sync.conflict.strategy.keep_both.badge", fallback: "双份保留")
        default: return nil
        }
    }

    var actionTitle: String {
        switch self {
        case .mergeLatest: return TroveL10n.t("sync.conflict.cta.merge", fallback: "合并最新更改")
        case .keepPrimary: return TroveL10n.t("sync.conflict.cta.keep_primary", fallback: "保留本机版本")
        case .keepConflict: return TroveL10n.t("sync.conflict.cta.keep_conflict", fallback: "采用冲突版本")
        case .keepBoth: return TroveL10n.t("sync.conflict.cta.keep_both", fallback: "保留两者并归档")
        }
    }

    var isLossless: Bool {
        self == .mergeLatest || self == .keepBoth
    }
}

private struct UnifiedConflictEntry: Identifiable {
    let id: String
    let nsFileVersion: CloudVersionDescriptor?
    let sqliteDiff: SyncConflictSqliteDiff?
}

struct SyncConflictResolveSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var libraryOps: LibraryOperationsController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
    }

    @ViewState private var isLoading: Bool = true
    @ViewState private var report: SyncConflictInspectReport? = nil
    @ViewState private var selectedStrategy: UnifiedSyncConflictStrategy = .mergeLatest
    @ViewState private var selectedConflictFile: String? = nil
    @ViewState private var selectedNSFileVersionId: String? = nil
    @ViewState private var inspectErrorMessage: String? = nil

    private var isResolving: Bool { libraryOps.isResolvingSyncConflict }
    private var completedReport: SyncConflictResolveReport? { libraryOps.lastSyncConflictReport }
    private var errorMessage: String? { libraryOps.syncConflictError ?? inspectErrorMessage }

    private var totalConflictCount: Int {
        let repCnt = report?.conflictFiles.count ?? appState.syncConflictFiles.count
        return max(repCnt, appState.cloudConflictVersions.count)
    }

    private var unifiedConflictEntries: [UnifiedConflictEntry] {
        var entries: [UnifiedConflictEntry] = []
        let versions = appState.cloudConflictVersions
        let diffs = report?.sqliteDiffs ?? []

        var diffByNSFVIdx: [Int: SyncConflictSqliteDiff] = [:]
        var matchedDiffFiles = Set<String>()
        for diff in diffs {
            if let idx = Self.nsfvIndex(from: diff.conflictFile), idx >= 0, idx < versions.count {
                diffByNSFVIdx[idx] = diff
                matchedDiffFiles.insert(diff.conflictFile)
            }
        }

        for (idx, ver) in versions.enumerated() {
            entries.append(UnifiedConflictEntry(
                id: "nsfv:\(ver.id)",
                nsFileVersion: ver,
                sqliteDiff: diffByNSFVIdx[idx]
            ))
        }

        for diff in diffs where !matchedDiffFiles.contains(diff.conflictFile) {
            entries.append(UnifiedConflictEntry(
                id: "diff:\(diff.conflictFile)",
                nsFileVersion: nil,
                sqliteDiff: diff
            ))
        }

        return entries
    }

    private func isEntrySelected(_ entry: UnifiedConflictEntry) -> Bool {
        if let ver = entry.nsFileVersion, selectedNSFileVersionId == ver.id {
            return true
        }
        if let diff = entry.sqliteDiff, selectedConflictFile == diff.conflictFile {
            return true
        }
        return false
    }

    private func selectEntry(_ entry: UnifiedConflictEntry) {
        selectedNSFileVersionId = entry.nsFileVersion?.id
        selectedConflictFile = entry.sqliteDiff?.conflictFile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()

            if let done = completedReport {
                resolvedSummaryBody(done)
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(TroveL10n.t("sync.conflict.loading", fallback: "正在分析主库、云盘冲突副本与 iCloud 版本差异…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !unifiedConflictEntries.isEmpty || (report?.hasConflict ?? false) || !appState.syncConflictFiles.isEmpty {
                            reassuranceCallout
                        }

                        if !unifiedConflictEntries.isEmpty {
                            unifiedConflictsSection
                        } else if let rep = report {
                            unstructuredConflictFilesSection(rep)
                        } else if !appState.syncConflictFiles.isEmpty {
                            fallbackConflictFilesSection
                        }

                        strategyPickerSection

                        if let err = errorMessage, !err.isEmpty {
                            AIWarningBanner(err)
                        }
                    }
                    .padding(20)
                }
                .frame(maxHeight: 440)
            }

            Divider()
            footerBar
        }
        .frame(width: 620)
        .onAppear {
            if completedReport == nil && !isResolving {
                loadInspectReport(isRedetect: false)
            } else {
                isLoading = false
            }
        }
        .onDisappear {
            if !libraryOps.isResolvingSyncConflict {
                AppState.cleanupConflictStageDirectory()
            }
        }
    }

    private var reassuranceCallout: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.shield.fill")
                .font(.body)
                .foregroundStyle(Color.green)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(TroveL10n.t("sync.conflict.reassure.title", fallback: "你的原始素材文件均安全无损"))
                    .font(.callout.weight(.semibold))
                Text(TroveL10n.t(
                    "sync.conflict.reassure.body",
                    fallback: "多台设备在短时间内同时修改了资源库索引，Trove 已自动切为只读以防覆盖。选取下方版本与恢复方式即可恢复编辑，替换前的索引会自动备份。"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.22), lineWidth: 0.7)
        )
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        let isFullyRecovered: Bool = {
            guard let done = completedReport else { return false }
            return done.remainingConflicts.isEmpty && appState.cloudConflictVersions.isEmpty && appState.isWritable
        }()
        return HStack(spacing: 12) {
            Image(systemName: completedReport != nil ? (isFullyRecovered ? "checkmark.shield.fill" : "exclamationmark.triangle.fill") : "exclamationmark.triangle.fill")
                .font(.system(size: 24))
                .foregroundStyle(completedReport != nil ? (isFullyRecovered ? Color.green : Color.orange) : Color.red)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    completedReport != nil
                        ? (isFullyRecovered
                            ? TroveL10n.t("sync.conflict.header.recovered", fallback: "云同步冲突已安全恢复")
                            : TroveL10n.t("sync.conflict.header.done_readonly", fallback: "冲突处理已完成（资源库当前仍只读）"))
                        : TroveL10n.t("sync.conflict.header.title", fallback: "云同步冲突检视与恢复")
                )
                    .font(.headline)
                Text(TroveL10n.t("sync.conflict.header.subtitle", fallback: "所有被替换或移出的库索引副本都会先归档至库外本地备份目录，不会静默删除。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(TroveL10n.t("sync.conflict.a11y.close", fallback: "关闭冲突恢复窗口"))
            .help(isResolving ? TroveL10n.t("wizard.header.close_bg_help", fallback: "关闭向导（任务将在后台继续运行）") : TroveL10n.t("common.close", fallback: "关闭"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let done = completedReport {
                if !done.archiveDir.isEmpty {
                    Button(TroveL10n.t("sync.conflict.action.open_archive", fallback: "打开归档备份目录")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: done.archiveDir)])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) {
                    libraryOps.resetSyncConflictReportIfIdle()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(TroveL10n.t("sync.conflict.action.reveal_files", fallback: "在 Finder 定位冲突文件")) {
                    appState.revealSyncConflictFilesInFinder()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(TroveL10n.t("action.recheck", fallback: "重新检测")) {
                    loadInspectReport(isRedetect: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading || isResolving)

                Spacer()

                Button(
                    isResolving
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.cancel", fallback: "取消")
                ) {
                    if !isResolving {
                        AppState.cleanupConflictStageDirectory()
                    }
                    dismiss()
                }

                Button {
                    performResolve()
                } label: {
                    HStack(spacing: 6) {
                        if isResolving {
                            ProgressView().controlSize(.mini)
                        }
                        Text(
                            isResolving
                                ? TroveL10n.t("sync.conflict.action.resolving", fallback: "正在安全恢复…")
                                : selectedStrategy.actionTitle
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(selectedStrategy.isLossless ? Color.accentColor : Color.orange)
                .disabled(isLoading || isResolving || (!(report?.hasConflict ?? false) && appState.cloudConflictVersions.isEmpty))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Unified Conflict Cards (Paired iCloud Versions + Semantic Diffs)

    private var unifiedConflictsSection: some View {
        let entries = unifiedConflictEntries
        return VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(
                TroveL10n.t("sync.conflict.sec.unified", fallback: "检测到的冲突版本"),
                subtitle: TroveL10n.f("sync.conflict.sec.unified_sub", fallback: "%d 处冲突副本 · 点按选取要合并或采用的目标版本", entries.count)
            ) {
                if !appState.cloudConflictVersions.isEmpty {
                    AIStatusBadge(TroveL10n.t("sync.conflict.badge.icloud_version", fallback: "iCloud 版本"), style: .warning)
                }
            }

            VStack(spacing: 8) {
                ForEach(entries) { entry in
                    unifiedConflictCard(entry)
                    if let diff = entry.sqliteDiff, !diff.samples.isEmpty {
                        ConflictSampleView(appState: appState, samples: diff.samples, strategy: selectedStrategy.rawValue,
                                           selected: isEntrySelected(entry))
                    }
                }
            }
        }
    }

    private func unifiedConflictCard(_ entry: UnifiedConflictEntry) -> some View {
        let picked = isEntrySelected(entry)
        let ver = entry.nsFileVersion
        let diff = entry.sqliteDiff
        let isPackageConflict = ver.map { URL(fileURLWithPath: $0.targetPath).pathExtension.lowercased() == "trovelib" } ?? false

        let fileAttrs: [FileAttributeKey: Any]? = diff.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.conflictFile) }
        let modDate: Date? = ver?.modificationDate ?? (fileAttrs?[.modificationDate] as? Date)
        let byteSize: Int64 = (ver?.byteSize ?? 0) > 0
            ? (ver?.byteSize ?? 0)
            : ((fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0)

        let titleText: String = {
            if let ver {
                if let name = ver.savingComputerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    return name
                }
                return TroveL10n.t("sync.conflict.remote_device", fallback: "iCloud 远端设备")
            }
            if let diff {
                return friendlyConflictLabel(for: diff.conflictFile)
            }
            return TroveL10n.t("sync.conflict.label.icloud_generic", fallback: "iCloud 云端冲突版本")
        }()

        return Button {
            selectEntry(entry)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(picked ? Color.accentColor : Color.secondary)

                    Image(systemName: isPackageConflict ? "shippingbox.fill" : (ver != nil ? "laptopcomputer" : "doc.badge.clock"))
                        .font(.callout)
                        .foregroundStyle(.orange)

                    Text(titleText)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if ver != nil {
                        AIStatusBadge(
                            isPackageConflict
                                ? TroveL10n.t("sync.conflict.badge.pkg_conflict", fallback: "资源库包冲突")
                                : TroveL10n.t("sync.conflict.badge.db_conflict", fallback: "库索引冲突"),
                            style: isPackageConflict ? .warning : .neutral
                        )
                    }

                    Spacer(minLength: 4)

                    if byteSize > 0 {
                        Text(TroveFormat.formatStorageBytes(byteSize))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    if let diff {
                        Label(TroveL10n.f("sync.conflict.diff.primary_count", fallback: "主库 %@ 条", TroveFormat.count(diff.primaryCount)), systemImage: "internaldrive")
                        Label(TroveL10n.f("sync.conflict.diff.conflict_count", fallback: "冲突副本 %@ 条", TroveFormat.count(diff.conflictCount)), systemImage: "icloud")
                    } else if let ver {
                        Text(ver.displayName)
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let modDate {
                        Text(TroveL10n.f("sync.conflict.meta.modified", fallback: "修改：%@", Self.formatDate(modDate)))
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

                if let diff {
                    FlowLayout(spacing: 6, lineSpacing: 4) {
                        if diff.onlyInConflict > 0 {
                            AIStatusBadge(TroveL10n.f("sync.conflict.diff.only_conflict", fallback: "仅副本 +%d", diff.onlyInConflict), style: .warning)
                        }
                        if diff.conflictNewerCount > 0 {
                            AIStatusBadge(TroveL10n.f("sync.conflict.diff.conflict_newer", fallback: "副本较新 %d", diff.conflictNewerCount), style: .accent)
                        }
                        if diff.onlyInPrimary > 0 {
                            AIStatusBadge(TroveL10n.f("sync.conflict.diff.only_primary", fallback: "仅主库 +%d", diff.onlyInPrimary), style: .neutral)
                        }
                        if diff.modifiedBoth > 0 {
                            AIStatusBadge(TroveL10n.f("sync.conflict.diff.modified_both", fallback: "双端均改 %d", diff.modifiedBoth), style: .warning)
                        }
                        if diff.onlyInConflict == 0 && diff.conflictNewerCount == 0 && diff.onlyInPrimary == 0 && diff.modifiedBoth == 0 {
                            AIStatusBadge(TroveL10n.t("sync.conflict.diff.identical", fallback: "内容条目一致"), style: .active)
                        }
                    }

                    if let diffErr = diff.error, !diffErr.isEmpty {
                        Text(TroveL10n.f("sync.conflict.diff.read_note", fallback: "读取提示：%@", diffErr))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                picked ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(picked ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.09), lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func unstructuredConflictFilesSection(_ rep: SyncConflictInspectReport) -> some View {
        if !rep.conflictFiles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                AISectionHeader(TroveL10n.f("sync.conflict.sec.files_detected", fallback: "检测到 %d 个冲突副本文件", rep.conflictFiles.count))
                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rep.conflictFiles, id: \.self) { f in
                            Text("• \(friendlyConflictLabel(for: f))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
        } else if appState.cloudConflictVersions.isEmpty {
            AISurfaceCard {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(TroveL10n.t("sync.conflict.none_active", fallback: "未检测到活跃云同步冲突副本，点按「重新检测」即可恢复写入权限。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var fallbackConflictFilesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            AISectionHeader(TroveL10n.t("sync.conflict.sec.file_list", fallback: "冲突文件列表"))
            AISurfaceCard {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(appState.syncConflictFiles, id: \.self) { f in
                        Text("• \(friendlyConflictLabel(for: f))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private static func nsfvIndex(from rawPath: String) -> Int? {
        let name = URL(fileURLWithPath: rawPath).lastPathComponent
        guard let range = name.range(of: "_nsfv_") else { return nil }
        let suffix = name[range.upperBound...]
        let idxStr = suffix.prefix { $0.isNumber }
        return Int(idxStr)
    }

    /// Formats internal staged conflict filenames (e.g. `catalog_nsfv_0_....sqlite`) into
    /// human-readable labels using origin device name and modification timestamp when available.
    private func friendlyConflictLabel(for rawPath: String) -> String {
        let name = URL(fileURLWithPath: rawPath).lastPathComponent
        if name.contains("_nsfv_") {
            if let idx = Self.nsfvIndex(from: rawPath) {
                let versions = appState.cloudConflictVersions
                if idx >= 0 && idx < versions.count {
                    let v = versions[idx]
                    let origin = (v.savingComputerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let devicePart = origin.isEmpty ? TroveL10n.t("sync.conflict.another_mac", fallback: "另一台 Mac") : origin
                    if let dt = v.modificationDate {
                        return TroveL10n.f("sync.conflict.label.version_device_date", fallback: "云端冲突版本 #%d · %@ · %@", idx + 1, devicePart, Self.formatDate(dt))
                    }
                    return TroveL10n.f("sync.conflict.label.version_device", fallback: "云端冲突版本 #%d · %@", idx + 1, devicePart)
                }
                return TroveL10n.f("sync.conflict.label.version_n", fallback: "云端冲突版本 #%d", idx + 1)
            }
            return TroveL10n.t("sync.conflict.label.icloud_generic", fallback: "iCloud 云端冲突版本")
        }
        return name
    }

    // MARK: - Recovery Strategy Picker

    private var strategyPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(
                TroveL10n.t("sync.conflict.sec.strategy", fallback: "选择安全恢复策略"),
                subtitle: TroveL10n.t("sync.conflict.sec.strategy_sub", fallback: "原文件自动备份至库外，可随时回溯")
            )

            VStack(spacing: 6) {
                ForEach(UnifiedSyncConflictStrategy.allCases) { opt in
                    let active = selectedStrategy == opt
                    Button {
                        selectedStrategy = opt
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: active ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(opt.title)
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if let badge = opt.badgeText {
                                        AIStatusBadge(badge, style: opt == .mergeLatest ? .accent : .neutral)
                                    }
                                }
                                Text(opt.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                        .padding(10)
                        .background(
                            active ? Color.accentColor.opacity(0.09) : Color.primary.opacity(0.035),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(active ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.07), lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Resolved Summary View

    private func resolvedSummaryBody(_ done: SyncConflictResolveReport) -> some View {
        let remainingCount = done.remainingConflicts.count + appState.cloudConflictVersions.count
        let writableRecovered = (remainingCount == 0 && appState.isWritable)
        let titleText: String = {
            if writableRecovered {
                return TroveL10n.f("sync.conflict.summary.recovered", fallback: "已恢复写入权限（策略：%@）", selectedStrategy.title)
            }
            if remainingCount > 0 {
                return TroveL10n.f("sync.conflict.summary.remaining", fallback: "冲突恢复已执行，但仍有 %d 处未解决冲突（策略：%@）", remainingCount, selectedStrategy.title)
            }
            return TroveL10n.f("sync.conflict.summary.still_readonly", fallback: "冲突已处理，资源库当前仍为只读状态（策略：%@）", selectedStrategy.title)
        }()
        let subtitleText = writableRecovered
            ? TroveL10n.t("sync.conflict.summary.reloaded", fallback: "主库索引已通过校验并完成重新加载。")
            : appState.readOnlyReasonMessage

        return VStack(alignment: .leading, spacing: 14) {
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: writableRecovered ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(writableRecovered ? Color.green : Color.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(titleText)
                                .font(.callout.weight(.semibold))
                            Text(subtitleText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .padding(14)

                    AISurfaceDivider()

                    HStack(spacing: 16) {
                        summaryMetric(TroveL10n.t("sync.conflict.metric.inserted", fallback: "合并新增"), "\(done.mergedInserted)")
                        summaryMetric(TroveL10n.t("sync.conflict.metric.updated", fallback: "合并更新"), "\(done.mergedUpdated)")
                        summaryMetric(TroveL10n.t("sync.conflict.metric.archived", fallback: "已归档副本"), "\(done.archivedFiles.count)")
                        summaryMetric(TroveL10n.t("sync.conflict.metric.remaining", fallback: "剩余冲突"), "\(remainingCount)")
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    if remainingCount > 0 {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(TroveL10n.t("delivery.maint.left", fallback: "未解决的冲突")).font(.headline)
                            ForEach(done.remainingConflicts, id: \.self) { path in
                                Text(path).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            ForEach(appState.cloudConflictVersions) { version in
                                Text(version.displayName).font(.caption)
                            }
                        }.padding(.horizontal, 14).padding(.bottom, 10)
                    }
                    if !done.archiveDir.isEmpty {
                        AISurfaceDivider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(TroveL10n.t("sync.conflict.archive_path_title", fallback: "库外归档备份路径"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(done.archiveDir)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
            }
        }
        .padding(20)
    }

    private func summaryMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func loadInspectReport(isRedetect: Bool = false) {
        isLoading = true
        inspectErrorMessage = nil
        libraryOps.resetSyncConflictReportIfIdle()
        Task { @MainActor in
            let rep = await appState.inspectUnifiedConflicts()
            isLoading = false
            if let rep {
                report = rep
                if let firstEntry = unifiedConflictEntries.first {
                    selectEntry(firstEntry)
                } else {
                    selectedConflictFile = rep.conflictFiles.first
                    selectedNSFileVersionId = nil
                }
                if isRedetect && !rep.hasConflict && appState.cloudConflictVersions.isEmpty {
                    appState.refreshWritableStatus(silent: false)
                    appState.reloadLibrary()
                }
            } else if appState.cloudConflictVersions.isEmpty {
                selectedConflictFile = nil
                selectedNSFileVersionId = nil
                if isRedetect {
                    appState.refreshWritableStatus(silent: false)
                    appState.reloadLibrary()
                } else {
                    inspectErrorMessage = TroveL10n.t("sync.conflict.inspect_failed", fallback: "冲突检视失败，请点按「在 Finder 定位冲突文件」手动检查")
                }
            } else {
                selectedNSFileVersionId = appState.cloudConflictVersions.first?.id
                selectedConflictFile = nil
            }
        }
    }

    private func performResolve() {
        guard !isResolving else { return }
        inspectErrorMessage = nil
        let chosenNSFV = selectedNSFileVersionId.flatMap { vid in
            appState.cloudConflictVersions.first(where: { $0.id == vid })
        }
        libraryOps.startResolveSyncConflicts(
            strategy: selectedStrategy.rawValue,
            strategyTitle: selectedStrategy.title,
            conflictFile: selectedConflictFile,
            selectedNSFileVersion: chosenNSFV,
            revealBackupAfter: selectedStrategy == .keepBoth,
            appState: appState
        )
    }

    @MainActor
    private static func formatDate(_ date: Date) -> String {
        TroveViewFormatters.shortDateTime(date)
    }
}
