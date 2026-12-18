import SwiftUI

struct SyncConflictSample: Decodable, Identifiable, Sendable {
    let assetId: String
    let primaryMtimeMs: Int64
    let conflictMtimeMs: Int64
    let primaryName: String?
    let conflictName: String?
    let primaryDeleted: Bool
    let conflictDeleted: Bool
    let primaryStar: Int
    let conflictStar: Int
    let primaryTriage: Int
    let conflictTriage: Int
    let primaryAnnotation: String
    let conflictAnnotation: String
    let primaryTags: [String]
    let conflictTags: [String]
    let mergedTags: [String]
    let preferConflict: Bool
    var id: String { assetId }
    var sameTime: Bool { primaryName != nil && conflictName != nil && primaryMtimeMs == conflictMtimeMs }
}

struct ConflictSampleView: View {
    @ObservedObject var appState: AppState
    let samples: [SyncConflictSample]
    let strategy: String
    let selected: Bool

    var body: some View {
        DisclosureGroup(TroveL10n.f("delivery.maint.samples", fallback: "查看 %d 条差异样例", samples.count)) {
            VStack(alignment: .leading, spacing: 8) {
                Text(TroveL10n.t("delivery.maint.compare", fallback: "当前策略对这两个版本的预计结果。处理多个副本时，后续版本仍可能改变结果。")).foregroundStyle(.secondary)
                let hidden = appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey)
                ForEach(samples) { sample in
                    if !hidden.isEmpty && (sample.primaryName == nil || appState.isItemHiddenInLockedVault(itemId: sample.assetId)) {
                        Text(TroveL10n.t("delivery.maint.private", fallback: "已隐藏无权查看的记录。")).foregroundStyle(.secondary)
                    } else {
                        Divider()
                        if sample.sameTime { Text(TroveL10n.t("delivery.maint.tie", fallback: "修改时间相同，内容不同，请核对。")).foregroundStyle(.orange) }
                        HStack(alignment: .top, spacing: 14) {
                            details(sample, heading: TroveL10n.t("delivery.maint.local", fallback: "本机"), conflict: false)
                            details(sample, heading: TroveL10n.t("delivery.maint.remote", fallback: "副本"), conflict: true)
                            let useConflict = strategy == "merge_latest" ? sample.preferConflict : strategy == "keep_conflict" && selected
                            details(sample, heading: TroveL10n.t("delivery.maint.keep", fallback: "预计保留"), conflict: useConflict, merged: strategy == "merge_latest")
                        }
                    }
                }
            }.textSelection(.enabled)
        }
        .font(.caption).padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func details(_ sample: SyncConflictSample, heading: String, conflict: Bool, merged: Bool = false) -> some View {
        let name = conflict ? sample.conflictName : sample.primaryName
        let tags = merged ? sample.mergedTags : (conflict ? sample.conflictTags : sample.primaryTags)
        let annotation = conflict ? sample.conflictAnnotation : sample.primaryAnnotation
        let star = conflict ? sample.conflictStar : sample.primaryStar
        let mark = conflict ? sample.conflictTriage : sample.primaryTriage
        let date = conflict ? sample.conflictMtimeMs : sample.primaryMtimeMs
        return VStack(alignment: .leading, spacing: 4) {
            Text(heading).fontWeight(.semibold).foregroundStyle(.secondary)
            if let name {
                Text(name).fontWeight(.medium)
                if conflict ? sample.conflictDeleted : sample.primaryDeleted {
                    Text(TroveL10n.t("delivery.maint.deleted", fallback: "已移入废纸篓")).foregroundStyle(.orange)
                }
                if date > 0 {
                    Text(Date(timeIntervalSince1970: Double(date) / 1000).formatted(date: .abbreviated, time: .standard))
                        .foregroundStyle(.secondary)
                }
                Text("★ \(star) · \(TriageFlag(rawValue: mark)?.label ?? String(mark))")
                Text(TroveL10n.f("delivery.maint.tags", fallback: "标签 %@", tags.isEmpty ? "—" : tags.joined(separator: ", ")))
                Text(TroveL10n.f("delivery.maint.note", fallback: "注释 %@", annotation.isEmpty ? "—" : annotation))
            } else {
                Text(TroveL10n.t("delivery.maint.gone", fallback: "此版本中没有该素材")).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
