import AppKit
import SwiftUI

// MARK: - v0.9.5 / v1.0.0 Honest Four-State C2PA Content Credentials Badge & Provenance Section

extension C2PATrustVerdict {
    init(wireString: String?, verifiedChain: Bool, hasC2PA: Bool) {
        let norm = (wireString ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "verified", "trusted":
            self = .verified
        case "valid_untrusted_root", "untrusted_root", "self_signed":
            self = .validUntrustedRoot
        case "tampered", "mismatch", "invalid", "corrupted":
            self = .tampered
        case "unverified", "declared":
            self = .unverified
        case "none":
            self = .none
        default:
            if !hasC2PA {
                self = .none
            } else if verifiedChain {
                self = .verified
            } else {
                self = .unverified
            }
        }
    }

    var badgeLabel: String {
        switch self {
        case .verified:
            return TroveL10n.t("inspector.v100.c2pa.trust.verified", fallback: "已密码学验签")
        case .validUntrustedRoot:
            return TroveL10n.t("inspector.v100.c2pa.trust.untrusted_root", fallback: "未受信根证书")
        case .tampered:
            return TroveL10n.t("inspector.v100.c2pa.trust.tampered", fallback: "已篡改")
        case .unverified:
            return TroveL10n.t("inspector.v100.c2pa.trust.unverified", fallback: "已声明 · 未验签")
        case .none:
            return TroveL10n.t("inspector.v100.c2pa.trust.none", fallback: "无凭证")
        }
    }

    var detailLabel: String {
        switch self {
        case .verified:
            return TroveL10n.t("inspector.v100.c2pa.trust.verified_detail", fallback: "已验证密码学签名与官方信任链")
        case .validUntrustedRoot:
            return TroveL10n.t("inspector.v100.c2pa.trust.untrusted_detail", fallback: "签名与哈希完整，但签发根证书不在官方信任列表")
        case .tampered:
            return TroveL10n.t("inspector.v100.c2pa.trust.tampered_detail", fallback: "像素硬绑定哈希或签名不匹配，内容可能已被篡改或移植")
        case .unverified:
            return TroveL10n.t("inspector.v100.c2pa.trust.unverified_detail", fallback: "检测到 C2PA 声明清单，尚未完成密码学链式验签")
        case .none:
            return TroveL10n.t("inspector.v100.c2pa.trust.none_detail", fallback: "未检测到 C2PA 内容凭证")
        }
    }

    var tintColor: Color {
        switch self {
        case .verified: return .green
        case .validUntrustedRoot: return .orange
        case .tampered: return .red
        case .unverified: return .teal
        case .none: return .secondary
        }
    }

    var systemImage: String {
        switch self {
        case .verified: return "checkmark.seal.fill"
        case .validUntrustedRoot: return "exclamationmark.shield.fill"
        case .tampered: return "xmark.shield.fill"
        case .unverified: return "shield.lefthalf.filled"
        case .none: return "shield"
        }
    }
}

struct InspectorC2PABadgePill: View, Equatable {
    let sourceType: C2PADigitalSourceType
    let verifiedChain: Bool
    let issuer: String?
    var trustStatus: String? = nil

    private var verdict: C2PATrustVerdict {
        C2PATrustVerdict(wireString: trustStatus, verifiedChain: verifiedChain, hasC2PA: true)
    }

    var body: some View {
        let v = verdict
        let tint: Color = {
            switch v {
            case .tampered, .validUntrustedRoot:
                return v.tintColor
            case .unverified:
                return .secondary
            case .verified, .none:
                return Self.tintColor(for: sourceType)
            }
        }()
        let labelText: String = {
            switch v {
            case .tampered:
                return TroveL10n.t("inspector.v100.c2pa.tampered_pill", fallback: "C2PA 已篡改")
            case .validUntrustedRoot, .unverified:
                return "\(Self.shortLabel(for: sourceType)) · \(v.badgeLabel)"
            case .verified, .none:
                return Self.shortLabel(for: sourceType)
            }
        }()

        HStack(spacing: 4) {
            Image(systemName: (v == .tampered || v == .validUntrustedRoot || v == .unverified) ? v.systemImage : Self.iconName(for: sourceType, verified: v == .verified))
                .font(.caption2.weight(.semibold))
            Text(labelText)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
            if v == .verified {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2.weight(.semibold))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .help(
            issuer.map {
                TroveL10n.f("inspector.v095.c2pa.badge_issuer_help", fallback: "C2PA 内容凭证（%@） · 签发方：%@", v.badgeLabel, $0)
            } ?? v.detailLabel
        )
    }

    static func tintColor(for source: C2PADigitalSourceType) -> Color {
        switch source {
        case .camera: return .green
        case .aiGenerated: return .purple
        case .edited: return .blue
        case .unknown: return .teal
        }
    }

    static func iconName(for source: C2PADigitalSourceType, verified: Bool) -> String {
        switch source {
        case .camera: return verified ? "checkmark.seal.fill" : "camera.aperture"
        case .aiGenerated: return "wand.and.stars"
        case .edited: return "pencil.and.outline"
        case .unknown: return "checkmark.shield.fill"
        }
    }

    static func shortLabel(for source: C2PADigitalSourceType) -> String {
        switch source {
        case .camera: return TroveL10n.t("inspector.v095.c2pa.src.camera", fallback: "C2PA 相机实拍")
        case .aiGenerated: return TroveL10n.t("inspector.v095.c2pa.src.ai", fallback: "C2PA AI 生成")
        case .edited: return TroveL10n.t("inspector.v095.c2pa.src.edited", fallback: "C2PA 已编辑")
        case .unknown: return TroveL10n.t("inspector.v095.c2pa.src.unknown", fallback: "C2PA 内容凭证")
        }
    }
}

struct InspectorC2PAProvenanceSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    let hintHasC2PA: Bool
    let slabSummary: WallCardC2PASummary?
    var preloadedC2PA: AssetC2PAInfo? = nil
    var preloadedItemId: String = ""
    let animationsEnabled: Bool

    @ViewState private var c2paInfo: AssetC2PAInfo? = nil
    @ViewState private var hasLoaded: Bool = false

    private var effectiveC2PA: AssetC2PAInfo? {
        if preloadedItemId == itemId, let pre = preloadedC2PA {
            return pre
        }
        return c2paInfo
    }

    private var shouldRenderSection: Bool {
        hintHasC2PA || slabSummary != nil || (effectiveC2PA?.hasC2PA == true)
    }

    var body: some View {
        Group {
            if shouldRenderSection {
                let effectiveSource = effectiveC2PA?.digitalSourceType ?? slabSummary?.digitalSourceType ?? .unknown
                let effectiveIssuer = effectiveC2PA?.issuer ?? slabSummary?.issuer
                let verified = effectiveC2PA?.verifiedChain ?? false
                let trustStr = effectiveC2PA?.trustStatus
                let verdict = C2PATrustVerdict(wireString: trustStr, verifiedChain: verified, hasC2PA: true)

                TroveGlassDivider()
                InspectorDisclosureSection(
                    TroveL10n.t("inspector.v095.c2pa.title", fallback: "C2PA 内容凭证"),
                    initiallyExpanded: false,
                    animationsEnabled: animationsEnabled,
                    storageKey: "c2pa_provenance"
                ) {
                    InspectorC2PABadgePill(
                        sourceType: effectiveSource,
                        verifiedChain: verified,
                        issuer: effectiveIssuer,
                        trustStatus: trustStr
                    )
                    .equatable()
                } content: {
                    VStack(alignment: .leading, spacing: 6) {
                        InspectorDomainKVRow(
                            TroveL10n.t("inspector.v095.c2pa.source_label", fallback: "数字来源"),
                            InspectorC2PABadgePill.shortLabel(for: effectiveSource)
                        )
                        InspectorDomainKVRow(
                            TroveL10n.t("inspector.v100.c2pa.trust_label", fallback: "信任裁决"),
                            verdict.detailLabel
                        )
                        if let hb = effectiveC2PA?.hardBinding, !hb.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v100.c2pa.hard_binding", fallback: "像素硬绑定"),
                                hb
                            )
                        }
                        if let issuer = effectiveIssuer, !issuer.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.issuer", fallback: "签发方"),
                                issuer
                            )
                        }
                        if let gen = effectiveC2PA?.claimGenerator, !gen.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.generator", fallback: "生成工具"),
                                gen
                            )
                        }
                        if let signedAt = effectiveC2PA?.signedAt, !signedAt.isEmpty {
                            InspectorDomainKVRow(
                                TroveL10n.t("inspector.v095.c2pa.signed_at", fallback: "签发时间"),
                                signedAt
                            )
                        }
                        if let actions = effectiveC2PA?.actions, !actions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(TroveL10n.t("inspector.v095.c2pa.actions", fallback: "声明编辑操作"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                FlowLayout(spacing: 4, lineSpacing: 4) {
                                    ForEach(Array(actions.prefix(8).enumerated()), id: \.offset) { _, act in
                                        InspectorDomainChip(act, tint: .teal)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: "\(appState.libraryPath)|\(itemId)|\(preloadedItemId)|\(appState.libHandle?.rev ?? 0)") {
            if preloadedItemId == itemId {
                c2paInfo = preloadedC2PA
                hasLoaded = true
                return
            }
            hasLoaded = false
            c2paInfo = nil
            guard !itemId.isEmpty, let lib = appState.libHandle else { return }
            let iid = itemId
            let fetched = await Task.detached(priority: .utility) {
                lib.getC2PA(assetId: iid)
            }.value
            guard !Task.isCancelled else { return }
            c2paInfo = fetched
            hasLoaded = true
        }
    }
}

// MARK: - v0.9.5 Asset Revision Chain Section (listRevisions / createRevision / restoreRevision / deleteRevision)

struct InspectorRevisionChainSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    var itemName: String = ""
    var masterPath: String? = nil
    let slabRevisionCount: UInt16?
    let animationsEnabled: Bool

    @ViewState private var revisions: [AssetRevisionRecord] = []
    @ViewState private var isLoading: Bool = false
    @ViewState private var isMutating: Bool = false
    @ViewState private var showCreatePopover: Bool = false
    @ViewState private var draftLabel: String = ""
    @ViewState private var pendingDeleteRevision: AssetRevisionRecord? = nil
    @ViewState private var comparingRevision: AssetRevisionRecord? = nil
    @ViewState private var refreshNonce: UInt64 = 0

    private static let revDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()

    private var canMutateRevisions: Bool {
        appState.isWritable
            && appState.libraryKind == .troveManaged
            && !appState.isInPlaceLibrary
            && !appState.isApplePhotosLibrary
    }

    private var displayedCount: Int {
        max(revisions.count, Int(slabRevisionCount ?? 0))
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.v095.rev.title", fallback: "资产版本链"),
            initiallyExpanded: displayedCount > 0,
            animationsEnabled: animationsEnabled,
            storageKey: "revision_chain"
        ) {
            if displayedCount > 0 {
                Text("\(displayedCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.blue.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if appState.isInPlaceLibrary {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.caption2)
                            .foregroundStyle(.teal)
                            .padding(.top, 1)
                        Text(TroveL10n.t("inspector.v095.rev.inplace_readonly", fallback: "原位挂载库模式下版本链仅只读查看，绝不覆写磁盘原文件；托管库 (.trovelib) 支持新建快照与一键回滚。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        TroveGlassTokens.recessedWellFill,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                } else if appState.libraryKind == .eagleLegacy || appState.isApplePhotosLibrary {
                    Text(TroveL10n.t("inspector.v095.rev.managed_only", fallback: "资产版本链仅在 Trove 托管库 (.trovelib) 中可用。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 6) {
                        Button {
                            draftLabel = ""
                            showCreatePopover.toggle()
                        } label: {
                            Label(
                                TroveL10n.t("inspector.v095.rev.create_btn", fallback: "新建版本快照"),
                                systemImage: "clock.badge.checkmark"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canMutateRevisions || isMutating)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.rev.create_help", fallback: "为当前素材保存不可变历史版本快照")
                                : appState.readOnlyReasonMessage
                        )
                        .popover(isPresented: $showCreatePopover, arrowEdge: .leading) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(TroveL10n.t("inspector.v095.rev.create_popover_title", fallback: "保存新版本快照"))
                                    .font(.caption.weight(.semibold))
                                TroveGlassTextField(
                                    placeholder: TroveL10n.t("inspector.v095.rev.label_ph", fallback: "版本备注（如「定稿前调色」…）"),
                                    text: $draftLabel,
                                    font: .caption,
                                    showsClearButton: true,
                                    autoFocusOnAppear: true,
                                    onSubmit: { performCreateRevision() }
                                )
                                HStack {
                                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                                        showCreatePopover = false
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Spacer()
                                    Button(TroveL10n.t("inspector.v095.rev.confirm_create", fallback: "保存快照")) {
                                        performCreateRevision()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                            .frame(width: 260)
                            .troveGlassPanel(edge: .floating)
                        }

                        if isLoading || isMutating {
                            ProgressView()
                                .controlSize(.mini)
                        }

                        Spacer()
                    }
                }

                if revisions.isEmpty && !isLoading {
                    Text(TroveL10n.t("inspector.v095.rev.empty", fallback: "暂无历史版本快照"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(revisions) { rev in
                            revisionRow(rev)
                        }
                    }
                }
            }
        }
        .alert(
            TroveL10n.t("inspector.v095.rev.delete_alert_title", fallback: "删除历史版本快照？"),
            isPresented: Binding(
                get: { pendingDeleteRevision != nil },
                set: { if !$0 { pendingDeleteRevision = nil } }
            ),
            presenting: pendingDeleteRevision
        ) { rev in
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteRevision = nil
            }
            Button(TroveL10n.t("inspector.v095.rev.delete_confirm_btn", fallback: "删除快照"), role: .destructive) {
                pendingDeleteRevision = nil
                performDeleteRevision(rev)
            }
        } message: { rev in
            Text(
                TroveL10n.f(
                    "inspector.v095.rev.delete_alert_msg",
                    fallback: "将移除版本 v%lld（%@），当前主文件不受影响。",
                    rev.revNum,
                    rev.label.isEmpty ? sourceDisplayLabel(rev.source) : rev.label
                )
            )
        }
        .task(id: "\(appState.libraryPath)|\(itemId)|\(appState.libHandle?.rev ?? 0)|\(refreshNonce)") {
            await loadRevisions()
        }
        .sheet(item: $comparingRevision) { rev in
            RevisionCompareSheet(
                appState: appState,
                itemId: itemId,
                itemName: itemName,
                revision: rev,
                masterPath: masterPath,
                canRestore: canMutateRevisions,
                onRestore: {
                    performRestoreRevision(rev)
                }
            )
        }
    }

    private func revisionRow(_ rev: AssetRevisionRecord) -> some View {
        let titleText = rev.label.isEmpty ? sourceDisplayLabel(rev.source) : rev.label
        let dateText: String = {
            guard rev.createdAtMs > 0 else { return "" }
            return Self.revDateFormatter.string(from: Date(timeIntervalSince1970: Double(rev.createdAtMs) / 1000.0))
        }()
        let metaLine = [TroveFormat.bytes(rev.sizeBytes), dateText].filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(spacing: 7) {
            Text("v\(rev.revNum)")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.blue)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 1.5) {
                Text(titleText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(metaLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !appState.isInPlaceLibrary && appState.libraryKind == .troveManaged && !rev.relPath.isEmpty {
                Button {
                    comparingRevision = rev
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
                .help(TroveL10n.t("inspector.v095.rev.compare_help", fallback: "与当前主文件进行分屏卷帘 / ΔE00 对比预览"))
                .accessibilityLabel(TroveL10n.f("inspector.v095.rev.compare_a11y", fallback: "对比版本 v%lld 与当前文件", rev.revNum))
            }

            if canMutateRevisions {
                Button {
                    performRestoreRevision(rev)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
                .help(TroveL10n.t("inspector.v095.rev.restore_help", fallback: "恢复到此版本（自动备份当前主文件）"))
                .accessibilityLabel(TroveL10n.f("inspector.v095.rev.restore_a11y", fallback: "恢复到版本 v%lld", rev.revNum))

                Button {
                    pendingDeleteRevision = rev
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
                .help(TroveL10n.t("inspector.v095.rev.delete_help", fallback: "删除此历史快照"))
                .accessibilityLabel(TroveL10n.f("inspector.v095.rev.delete_a11y", fallback: "删除版本 v%lld", rev.revNum))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            TroveGlassTokens.controlSurfaceFill,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }

    private func sourceDisplayLabel(_ src: AssetRevisionSource) -> String {
        switch src {
        case .manual: return TroveL10n.t("inspector.v095.rev.src.manual", fallback: "手动快照")
        case .externalEdit: return TroveL10n.t("inspector.v095.rev.src.external", fallback: "外部编辑前备份")
        case .preRestore: return TroveL10n.t("inspector.v095.rev.src.prerestore", fallback: "回滚前自动备份")
        }
    }

    private func loadRevisions() async {
        guard !itemId.isEmpty, let lib = appState.libHandle, appState.libraryKind != .eagleLegacy else {
            revisions = []
            return
        }
        isLoading = true
        let iid = itemId
        let fetched = await Task.detached(priority: .utility) {
            lib.listRevisions(assetId: iid) ?? []
        }.value
        guard !Task.isCancelled else { return }
        revisions = fetched.sorted { $0.revNum > $1.revNum }
        isLoading = false
    }

    private func performCreateRevision() {
        showCreatePopover = false
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        draftLabel = ""
        isMutating = true
        appState.writeQueue.async {
            let created = lib.createRevision(assetId: iid, label: label.isEmpty ? nil : label, source: .manual)
            DispatchQueue.main.async {
                isMutating = false
                if let res = created {
                    refreshNonce &+= 1
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.created_toast", fallback: "已创建版本快照 v%lld", res.revNum),
                        severity: .success
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.create_failed", fallback: "创建版本快照失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private func performRestoreRevision(_ rev: AssetRevisionRecord) {
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let memberId = rev.memberId
        let revNum = rev.revNum
        isMutating = true
        appState.writeQueue.async {
            let restored = lib.restoreRevision(assetId: iid, memberId: memberId, backupCurrent: true)
            DispatchQueue.main.async {
                isMutating = false
                if restored != nil {
                    refreshNonce &+= 1
                    appState.mediaPipeline?.invalidateItem(itemId: iid)
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    CoreSpotlightIndexer.shared.scheduleIncrementalSync(for: appState, reason: "revision_restore")
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.restored_toast", fallback: "已恢复到版本 v%lld（当前原件已自动备份）", revNum),
                        severity: .success
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.restore_failed", fallback: "恢复版本失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private func performDeleteRevision(_ rev: AssetRevisionRecord) {
        guard canMutateRevisions else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        let memberId = rev.memberId
        let revNum = rev.revNum
        isMutating = true
        appState.writeQueue.async {
            let deleted = lib.deleteRevision(assetId: iid, memberId: memberId)
            DispatchQueue.main.async {
                isMutating = false
                if deleted != nil {
                    refreshNonce &+= 1
                    appState.loadPrimaryInspector(immediate: true)
                    appState.wallView?.requestRender()
                    appState.showToast(
                        TroveL10n.f("inspector.v095.rev.deleted_toast", fallback: "已删除版本快照 v%lld", revNum)
                    )
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.rev.delete_failed", fallback: "删除版本快照失败"),
                        severity: .warning
                    )
                }
            }
        }
    }
}

// MARK: - v0.9.5 AIGC Lineage & One-Click LUT Reference Linker Section

struct InspectorAssetLineageSection: View {
    @ObservedObject var appState: AppState
    let itemId: String
    let normExt: String
    let links: [AssetLinkRecord]
    let slabLinkCount: UInt16?
    let hasAIMeta: Bool
    let animationsEnabled: Bool

    @ViewState private var isReconciling: Bool = false
    @ViewState private var showLUTPickerPopover: Bool = false
    @ViewState private var lutSearchQuery: String = ""
    @ViewState private var lutCandidates: [(id: String, name: String, ext: String)] = []
    @ViewState private var isLoadingLUTCandidates: Bool = false

    private var effectiveLinkCount: Int {
        max(links.count, Int(slabLinkCount ?? 0))
    }

    private var isSelfLUT: Bool {
        normExt == "cube" || normExt == "3dl" || normExt == "look"
    }

    private var filteredLUTCandidates: [(id: String, name: String, ext: String)] {
        let q = lutSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return lutCandidates }
        return lutCandidates.filter {
            $0.name.lowercased().contains(q) || $0.ext.lowercased().contains(q)
        }
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.v095.lineage.title", fallback: "血缘关联与 LUT 参考"),
            initiallyExpanded: effectiveLinkCount > 0 || hasAIMeta,
            animationsEnabled: animationsEnabled
        ) {
            if effectiveLinkCount > 0 {
                Text("\(effectiveLinkCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.cyan.opacity(0.14), in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if links.isEmpty {
                    Text(TroveL10n.t("inspector.v095.lineage.empty", fallback: "尚未建立血缘或 LUT 参考关联"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(links.prefix(12)) { link in
                            lineageLinkRow(link)
                        }
                    }
                }

                // Action Row: Auto-Reconcile AIGC Lineage + One-Click LUT Reference Linker
                HStack(spacing: 6) {
                    if appState.libraryKind != .eagleLegacy {
                        Button {
                            reconcileAIGCLineage()
                        } label: {
                            HStack(spacing: 4) {
                                if isReconciling {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "point.3.connected.trianglepath.dotted")
                                }
                                Text(TroveL10n.t("inspector.v095.lineage.reconcile_btn", fallback: "对齐 AIGC 血缘"))
                                    .lineLimit(1)
                            }
                            .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable || isReconciling)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.lineage.reconcile_help", fallback: "自动解析并关联本素材的 Prompt、工作流与模型血缘")
                                : appState.readOnlyReasonMessage
                        )
                    }

                    if !isSelfLUT {
                        Button {
                            lutSearchQuery = ""
                            showLUTPickerPopover.toggle()
                        } label: {
                            Label(
                                TroveL10n.t("inspector.v095.lineage.link_lut_btn", fallback: "关联 LUT"),
                                systemImage: "camera.filters"
                            )
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)
                        .help(
                            appState.isWritable
                                ? TroveL10n.t("inspector.v095.lineage.link_lut_help", fallback: "为当前素材一键建立 lut_reference 调色预设关联")
                                : appState.readOnlyReasonMessage
                        )
                        .popover(isPresented: $showLUTPickerPopover, arrowEdge: .leading) {
                            lutPickerPopoverContent
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func lineageLinkRow(_ link: AssetLinkRecord) -> some View {
        let isOutgoing = (link.srcAssetId == itemId)
        let targetId = isOutgoing ? link.dstAssetId : link.srcAssetId
        let isVaultHidden = appState.isItemHiddenInLockedVault(itemId: targetId)
        let targetIdx = isVaultHidden ? nil : appState.itemIndex(forItemId: targetId)
        let targetName: String = {
            if isVaultHidden {
                return TroveL10n.t("inspector.v095.lineage.vault_hidden", fallback: "私密空间关联项（已锁定）")
            }
            return targetIdx.flatMap { appState.libHandle?.itemBrief(itemIdx: $0)?.name }
                ?? String(targetId.prefix(14))
        }()
        let badgeColor = Self.colorForLinkKind(link.linkKind)

        return Button {
            if let idx = targetIdx {
                appState.openLightbox(itemIdx: idx)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Self.iconForLinkKind(link.linkKind))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badgeColor)
                Text(targetName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isVaultHidden ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.labelForLinkKind(link.linkKind))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(badgeColor.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                TroveGlassTokens.controlSurfaceFill,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(targetIdx == nil)
    }

    private var lutPickerPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(TroveL10n.t("inspector.v095.lineage.lut_picker_title", fallback: "选择 LUT 调色预设 (lut_reference)"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if isLoadingLUTCandidates {
                    ProgressView()
                        .controlSize(.mini)
                }
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("inspector.v095.lineage.lut_search_ph", fallback: "筛选 .cube / .3dl / .look 名称…"),
                text: $lutSearchQuery,
                leadingIcon: "magnifyingglass",
                font: .caption,
                showsClearButton: true,
                autoFocusOnAppear: true
            )

            if filteredLUTCandidates.isEmpty && !isLoadingLUTCandidates {
                Text(TroveL10n.t("inspector.v095.lineage.lut_empty", fallback: "当前资源库中未找到 .cube / .3dl / .look 调色文件"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(filteredLUTCandidates.prefix(40), id: \.id) { lut in
                            Button {
                                showLUTPickerPopover = false
                                appState.createAssetLink(
                                    srcId: itemId,
                                    dstId: lut.id,
                                    linkKind: "lut_reference"
                                ) { ok in
                                    if ok {
                                        appState.loadPrimaryInspector(immediate: true)
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "camera.filters")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                    Text(lut.name)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(lut.ext.uppercased())
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(
                                    TroveGlassTokens.recessedWellFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 284)
        .troveGlassPanel(edge: .floating)
        .task {
            await loadLUTCandidates()
        }
    }

    private func loadLUTCandidates() async {
        guard let lib = appState.libHandle else {
            lutCandidates = []
            return
        }
        isLoadingLUTCandidates = true
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: hiddenVaultIds)
        let currentId = itemId
        let found: [(id: String, name: String, ext: String)] = await Task.detached(priority: .userInitiated) {
            var seen = Set<String>()
            var out: [(String, String, String)] = []
            for ext in ["cube", "3dl", "look"] {
                let effectiveQuery = vaultClause.isEmpty ? "ext:\(ext)" : "ext:\(ext) \(vaultClause)"
                guard let qh = lib.runQueryV2(q: effectiveQuery) else { continue }
                let cap = min(qh.total, 80)
                for pos in 0..<cap {
                    guard let idx = qh.itemIdx(at: pos),
                          let brief = lib.itemBrief(itemIdx: idx),
                          !brief.id.isEmpty,
                          brief.id != currentId
                    else { continue }
                    if !hiddenVaultIds.isEmpty,
                       brief.folders.contains(where: { hiddenVaultIds.contains($0) })
                    {
                        continue
                    }
                    if seen.insert(brief.id).inserted {
                        out.append((brief.id, brief.name, brief.ext))
                    }
                }
            }
            return out.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
        }.value
        guard !Task.isCancelled else { return }
        lutCandidates = found
        isLoadingLUTCandidates = false
    }

    private func reconcileAIGCLineage() {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !itemId.isEmpty else { return }
        let iid = itemId
        isReconciling = true
        appState.writeQueue.async {
            let res = lib.reconcileAIGCLinks(assetIds: [iid], dryRun: false)
            DispatchQueue.main.async {
                isReconciling = false
                if let res {
                    if res.created > 0 {
                        appState.loadPrimaryInspector(immediate: true)
                        appState.showToast(
                            TroveL10n.f("inspector.v095.lineage.reconcile_done", fallback: "已自动建立 %d 条 AIGC 血缘关联", res.created),
                            severity: .success
                        )
                    } else {
                        appState.showToast(
                            TroveL10n.t("inspector.v095.lineage.reconcile_none", fallback: "未发现可新增的 AIGC 血缘关联（或已全部对齐）")
                        )
                    }
                } else {
                    appState.showToast(
                        TroveL10n.t("inspector.v095.lineage.reconcile_failed", fallback: "对齐 AIGC 血缘失败"),
                        severity: .warning
                    )
                }
            }
        }
    }

    private static func iconForLinkKind(_ kind: String) -> String {
        switch kind {
        case "prompt_output": return "text.quote"
        case "workflow_output": return "point.3.connected.trianglepath.dotted"
        case "model_sample": return "cpu"
        case "lut_reference": return "camera.filters"
        case "book_excerpt": return "book.pages"
        case "derived_from": return "arrow.branch"
        default: return "link"
        }
    }

    private static func colorForLinkKind(_ kind: String) -> Color {
        switch kind {
        case "prompt_output", "workflow_output", "model_sample": return .purple
        case "lut_reference": return .orange
        case "book_excerpt": return .teal
        case "derived_from": return .blue
        default: return .cyan
        }
    }

    private static func labelForLinkKind(_ kind: String) -> String {
        switch kind {
        case "prompt_output": return TroveL10n.t("model.cond.link.prompt_output", fallback: "Prompt 产出")
        case "workflow_output": return TroveL10n.t("model.cond.link.workflow_output", fallback: "工作流产出")
        case "model_sample": return TroveL10n.t("model.cond.link.model_sample", fallback: "模型示例")
        case "lut_reference": return TroveL10n.t("model.cond.link.lut_reference", fallback: "LUT 参考")
        case "book_excerpt": return TroveL10n.t("model.cond.link.book_excerpt", fallback: "画册摘页")
        case "derived_from": return TroveL10n.t("model.cond.link.derived_from", fallback: "衍生来源")
        default: return TroveL10n.t("model.cond.link.related", fallback: "一般关联")
        }
    }
}

