import AppKit
import SwiftUI

/// Visual Split-Wipe / Onion-Skin / CIEDE2000 ΔE00 comparison sheet comparing an immutable
/// historical `.trovelib` revision snapshot against the current master asset (I10).
/// Strictly read-only preview with canonical path-boundary enforcement and optional restore CTA.
struct RevisionCompareSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case splitWipe
        case onionSkin
        case difference
        case peekRevision

        var id: String { rawValue }

        var label: String {
            switch self {
            case .splitWipe: return TroveL10n.t("compare.mode.split_wipe", fallback: "分屏卷帘")
            case .onionSkin: return TroveL10n.t("compare.mode.onion_skin", fallback: "洋葱皮叠透")
            case .difference: return TroveL10n.t("compare.mode.difference", fallback: "差异热图")
            case .peekRevision: return TroveL10n.t("inspector.v095.rev.mode_peek", fallback: "仅看快照")
            }
        }
    }

    @ObservedObject var appState: AppState
    let itemId: String
    let itemName: String
    let revision: AssetRevisionRecord
    let masterPath: String?
    let canRestore: Bool
    let onRestore: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemColorScheme
    @StateObject private var stageController = MetalMediaStageController()
    @ViewState private var mode: Mode = .splitWipe
    @ViewState private var onionOpacity: Double = 0.5
    @ViewState private var resolvedRevisionPath: String? = nil
    @ViewState private var boundaryError: String? = nil

    private var masterSizeBytes: Int64? {
        guard let masterPath, !masterPath.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: masterPath),
              let sz = attrs[.size] as? NSNumber
        else { return nil }
        return sz.int64Value
    }

    /// Fail-closed canonical path containment check: revision snapshot must resolve strictly inside `appState.libraryPath`.
    private static func validateRevisionPath(relPath: String, libraryPath: String) -> String? {
        let trimmedRel = relPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRel.isEmpty, !libraryPath.isEmpty else { return nil }
        let rootURL = URL(fileURLWithPath: libraryPath).standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : (rootURL.path + "/")
        let candidateURL = rootURL.appendingPathComponent(trimmedRel).standardizedFileURL.resolvingSymlinksInPath()
        guard candidateURL.path.hasPrefix(rootPrefix) else { return nil }
        guard FileManager.default.fileExists(atPath: candidateURL.path) else { return nil }
        return candidateURL.path
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            TroveGlassDivider()

            ZStack {
                if let err = boundaryError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield")
                            .font(.system(size: 36))
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    MetalMediaStageView(controller: stageController)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if mode != .peekRevision {
                        VStack {
                            HStack {
                                Text(TroveL10n.f("inspector.v095.rev.compare_badge_current", fallback: "当前主文件 · %@", masterSizeBytes.map(TroveFormat.bytes) ?? "—"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .troveDarkStageGlassPill(interactive: false)
                                Spacer()
                                Text(TroveL10n.f("inspector.v095.rev.compare_badge_rev", fallback: "历史版本 v%lld · %@", revision.revNum, TroveFormat.bytes(revision.sizeBytes)))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .troveDarkStageGlassPill(interactive: false)
                            }
                            .padding(12)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))

            TroveGlassDivider()

            footerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 780, idealWidth: 960, minHeight: 560, idealHeight: 680)
        .onAppear {
            loadStage()
        }
        .troveOnChange(of: mode) { _, _ in
            syncCompareMode()
        }
        .troveOnChange(of: onionOpacity) { _, next in
            stageController.onionOpacity = Float(next)
            stageController.stageView?.syncFromController()
        }
        .onDisappear {
            stageController.releaseInstrumentsGPU()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("v\(revision.revNum)")
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                    Text(itemName.isEmpty ? itemId : itemName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !revision.label.isEmpty {
                    Text(revision.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)
            .disabled(boundaryError != nil || masterPath == nil)
        }
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            if mode == .onionSkin && boundaryError == nil {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("inspector.v095.rev.current_short", fallback: "当前"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $onionOpacity, in: 0...1)
                        .frame(width: 180)
                    Text("v\(revision.revNum) (\(Int((onionOpacity * 100).rounded()))%)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if mode == .difference && boundaryError == nil {
                HStack(spacing: 6) {
                    ForEach(StageDifferenceMetric.allCases) { metric in
                        let active = stageController.differenceMetric == metric
                        Button {
                            stageController.differenceMetric = metric
                            stageController.stageView?.syncFromController()
                        } label: {
                            Text(metric.shortLabel)
                                .font(.caption2.weight(active ? .semibold : .medium))
                                .foregroundStyle(active ? Color.white : Color.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(active ? Color.accentColor : Color.secondary.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                Text(TroveL10n.t("inspector.v095.rev.compare_hint", fallback: "拖动中线对比当前主文件与历史快照，支持滚轮缩放查看像素细节"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button(TroveL10n.t("common.close", fallback: "关闭")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            if canRestore && !appState.isInPlaceLibrary && appState.libraryKind == .troveManaged {
                Button {
                    dismiss()
                    onRestore()
                } label: {
                    Label(
                        TroveL10n.f("inspector.v095.rev.restore_cta", fallback: "恢复到 v%lld", revision.revNum),
                        systemImage: "arrow.uturn.backward.circle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.isWritable)
            }
        }
    }

    private func loadStage() {
        guard !appState.isInPlaceLibrary, appState.libraryKind == .troveManaged else {
            boundaryError = TroveL10n.t("inspector.v095.rev.managed_only", fallback: "资产版本链仅在 Trove 托管库 (.trovelib) 中可用。")
            return
        }
        guard let safeRevPath = Self.validateRevisionPath(relPath: revision.relPath, libraryPath: appState.libraryPath) else {
            boundaryError = TroveL10n.t("inspector.v095.rev.compare_missing", fallback: "无法定位此历史版本快照文件，或快照位于库目录边界之外。")
            return
        }
        resolvedRevisionPath = safeRevPath
        boundaryError = nil
        stageController.backdropStyle = appState.lightboxStageBackground.resolvedMetalBackdropStyle(
            for: systemColorScheme,
            checkerboard: false
        )
        stageController.hdrDisplayMode = appState.displayOptions.hdrDisplayMode
        stageController.splitPosition = 0.5
        stageController.onionOpacity = Float(onionOpacity)
        if masterPath == nil || masterPath?.isEmpty == true {
            mode = .peekRevision
        }
        syncCompareMode()
    }

    private func syncCompareMode() {
        guard let revPath = resolvedRevisionPath else { return }
        if mode == .peekRevision || masterPath == nil || masterPath?.isEmpty == true {
            stageController.compareMode = .single
            stageController.loadSecondary(path: nil)
            stageController.loadPrimary(
                path: revPath,
                itemId: itemId,
                mediaPipeline: appState.mediaPipeline,
                resetView: true
            )
            stageController.stageView?.syncFromController()
            return
        }
        guard let mPath = masterPath else { return }
        switch mode {
        case .splitWipe: stageController.compareMode = .splitWipe
        case .onionSkin: stageController.compareMode = .onionSkin
        case .difference: stageController.compareMode = .difference
        case .peekRevision: stageController.compareMode = .single
        }
        stageController.loadPrimary(
            path: mPath,
            itemId: itemId,
            mediaPipeline: appState.mediaPipeline,
            resetView: false
        )
        stageController.loadSecondary(
            path: revPath,
            itemId: itemId,
            mediaPipeline: appState.mediaPipeline
        )
        stageController.stageView?.syncFromController()
    }
}
