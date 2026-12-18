import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 2. Camelot / BPM / UCS v8.2 Harmonic Compatibility Matcher & Recommendation Strip

struct CamelotCode: Equatable, Hashable, Sendable {
    let number: Int   // 1...12
    let letter: String // "A" (minor) or "B" (major)

    var label: String { "\(number)\(letter)" }

    /// Parses either Camelot (`"8A"`, `"12B"`) or standard musical notation (`"Am"`, `"C major"`, `"F#m"`, `"Bb"`).
    static func parse(_ raw: String?) -> CamelotCode? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let upper = s.uppercased()

        // 1. Direct Camelot notation (e.g. "8A", "12B", "08A")
        if let last = upper.last, last == "A" || last == "B" {
            let numStr = String(upper.dropLast()).trimmingCharacters(in: .whitespaces)
            if let num = Int(numStr), (1...12).contains(num) {
                return CamelotCode(number: num, letter: String(last))
            }
        }

        // 2. Standard musical key notation -> Camelot wheel mapping
        let cleaned = upper
            .replacingOccurrences(of: "MINOR", with: "M")
            .replacingOccurrences(of: "MIN", with: "M")
            .replacingOccurrences(of: "MAJOR", with: "")
            .replacingOccurrences(of: "MAJ", with: "")
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "B")
            .replacingOccurrences(of: " ", with: "")

        let table: [String: (Int, String)] = [
            // Minor (A ring)
            "ABM": (1, "A"), "G#M": (1, "A"),
            "EBM": (2, "A"), "D#M": (2, "A"),
            "BBM": (3, "A"), "A#M": (3, "A"),
            "FM": (4, "A"),
            "CM": (5, "A"),
            "GM": (6, "A"),
            "DM": (7, "A"),
            "AM": (8, "A"),
            "EM": (9, "A"),
            "BM": (10, "A"),
            "F#M": (11, "A"), "GBM": (11, "A"),
            "C#M": (12, "A"), "DBM": (12, "A"),
            // Major (B ring)
            "B": (1, "B"), "CB": (1, "B"),
            "F#": (2, "B"), "GB": (2, "B"),
            "DB": (3, "B"), "C#": (3, "B"),
            "AB": (4, "B"), "G#": (4, "B"),
            "EB": (5, "B"), "D#": (5, "B"),
            "BB": (6, "B"), "A#": (6, "B"),
            "F": (7, "B"),
            "C": (8, "B"),
            "G": (9, "B"),
            "D": (10, "B"),
            "A": (11, "B"),
            "E": (12, "B"),
        ]
        if let hit = table[cleaned] {
            return CamelotCode(number: hit.0, letter: hit.1)
        }
        return nil
    }
}

struct HarmonicTrackMatch: Identifiable, Equatable, Sendable {
    let id: String
    let itemIdx: UInt32
    let title: String
    let path: String
    let bpm: Float?
    let bpmDeltaPercent: Float?
    let camelot: CamelotCode?
    let rawKey: String?
    let lufs: Double?
    let ucsCategory: String?
    let relationBadge: String
    let score: Double
}

enum CamelotHarmonicMatcher {
    static func camelotRelation(_ a: CamelotCode, _ b: CamelotCode) -> (score: Double, badge: String)? {
        if a == b {
            return (1.0, TroveL10n.t("audio.harmonic.same_key", fallback: "同调"))
        }
        if a.number == b.number && a.letter != b.letter {
            return (0.90, TroveL10n.t("audio.harmonic.relative_ring", fallback: "内外圈同调"))
        }
        if a.letter == b.letter {
            let diff = (b.number - a.number + 12) % 12
            if diff == 1 {
                return (0.92, "+1 \(b.label)")
            } else if diff == 11 {
                return (0.92, "-1 \(b.label)")
            }
        }
        return nil
    }

    static func bpmMatchDeltaPercent(_ baseBpm: Float, _ candBpm: Float) -> Float? {
        guard baseBpm > 20, candBpm > 20 else { return nil }
        let candidates = [candBpm, candBpm * 2.0, candBpm * 0.5]
        var bestPct: Float? = nil
        for c in candidates {
            let pct = ((c - baseBpm) / baseBpm) * 100.0
            if abs(pct) <= 6.0 {
                if bestPct == nil || abs(pct) < abs(bestPct!) {
                    bestPct = pct
                }
            }
        }
        return bestPct
    }

    static func ucsPrefix(_ ucs: String?) -> String? {
        guard let ucs else { return nil }
        let t = ucs.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !t.isEmpty else { return nil }
        return t.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " || $0 == "/" }).first.map(String.init)
    }

    nonisolated static func scanCompatibleTracksOffThread(
        lib: TroveLibraryHandle,
        currentItemId: String,
        currentBPM: Float?,
        currentKey: String?,
        currentUCS: String?,
        vaultFilter: StageVaultFilter = .none,
        limit: Int = 16
    ) -> [HarmonicTrackMatch] {
        scanCompatibleTracksInternal(
            lib: lib,
            currentItemId: currentItemId,
            currentBPM: currentBPM,
            currentKey: currentKey,
            currentUCS: currentUCS,
            vaultFilter: vaultFilter,
            limit: limit
        ).matches
    }

    struct UntaggedAudioCandidate: Sendable {
        let id: String
        let itemIdx: UInt32
        let title: String
        let path: String
        let lufs: Double?
        let ucs: String?
        let taggedBpm: Float?
        let taggedKey: String?
    }

    /// Async wrapper used by `HarmonicCompatibilityStripView`: scans tagged metadata + `TWF3` MIR cache first,
    /// and if matches are scarce, runs bounded pure-vDSP MIR analysis on up to 6 untagged local candidates
    /// (persisting results into out-of-library `TWF3` cache) so tagless sample packs & BGM match seamlessly.
    static func scanCompatibleTracks(
        lib: TroveLibraryHandle,
        currentItemId: String,
        currentBPM: Float?,
        currentKey: String?,
        currentUCS: String?,
        vaultFilter: StageVaultFilter = .none,
        limit: Int = 16
    ) async -> [HarmonicTrackMatch] {
        let initial = await Task.detached(priority: .utility) {
            scanCompatibleTracksInternal(
                lib: lib,
                currentItemId: currentItemId,
                currentBPM: currentBPM,
                currentKey: currentKey,
                currentUCS: currentUCS,
                vaultFilter: vaultFilter,
                limit: limit
            )
        }.value

        var matches = initial.matches
        if matches.count >= min(limit, 6) || initial.untaggedPending.isEmpty {
            return Array(matches.prefix(limit))
        }

        let baseCamelot = CamelotCode.parse(currentKey)
        let baseUCSPrefix = ucsPrefix(currentUCS)
        var existingIds = Set(matches.map(\.id))

        for cand in initial.untaggedPending.prefix(6) {
            if Task.isCancelled { break }
            guard let summary = await AudioWaveformStore.shared.analyze(
                assetId: cand.id,
                filePath: cand.path,
                barCount: 160
            ) else { continue }
            let effBpm = cand.taggedBpm ?? summary.mir?.estimatedBPM
            let effKey = (cand.taggedKey?.isEmpty == false ? cand.taggedKey : nil) ?? summary.mir?.camelotLabel
            let effLufs = cand.lufs ?? (summary.approxLUFS.isFinite ? summary.approxLUFS : nil)
            if let match = evaluateCandidate(
                id: cand.id,
                itemIdx: cand.itemIdx,
                title: cand.title,
                path: cand.path,
                bpm: effBpm,
                rawKey: effKey,
                lufs: effLufs,
                ucs: cand.ucs,
                currentBPM: currentBPM,
                baseCamelot: baseCamelot,
                baseUCSPrefix: baseUCSPrefix
            ), existingIds.insert(match.id).inserted {
                matches.append(match)
            }
        }

        matches.sort { a, b in
            if abs(a.score - b.score) > 0.001 { return a.score > b.score }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        return Array(matches.prefix(limit))
    }

    private nonisolated static func evaluateCandidate(
        id: String,
        itemIdx: UInt32,
        title: String,
        path: String,
        bpm: Float?,
        rawKey: String?,
        lufs: Double?,
        ucs: String?,
        currentBPM: Float?,
        baseCamelot: CamelotCode?,
        baseUCSPrefix: String?
    ) -> HarmonicTrackMatch? {
        let candCamelot = CamelotCode.parse(rawKey)
        let bpmDelta: Float? = {
            guard let b = currentBPM, let c = bpm else { return nil }
            return bpmMatchDeltaPercent(b, c)
        }()
        let keyRel: (score: Double, badge: String)? = {
            guard let a = baseCamelot, let b = candCamelot else { return nil }
            return camelotRelation(a, b)
        }()
        let candUCSPrefix = ucsPrefix(ucs)
        let sameUCS = (baseUCSPrefix != nil && candUCSPrefix != nil && baseUCSPrefix == candUCSPrefix)

        var score = 0.0
        var badges: [String] = []
        if let rel = keyRel {
            score += rel.score * 1.6
            badges.append(rel.badge)
        }
        if let pct = bpmDelta {
            let closeness = max(0.0, 1.0 - Double(abs(pct)) / 6.0)
            score += 1.2 + closeness * 0.6
            badges.append(String(format: "%+.1f%% BPM", pct))
        }
        if sameUCS, let u = ucs {
            score += 0.75
            badges.append("UCS \(u)")
        }
        if currentBPM != nil && baseCamelot != nil && bpmDelta == nil && keyRel == nil && !sameUCS {
            return nil
        }
        guard score > 0.5 else { return nil }

        return HarmonicTrackMatch(
            id: id.isEmpty ? path : id,
            itemIdx: itemIdx,
            title: title,
            path: path,
            bpm: bpm,
            bpmDeltaPercent: bpmDelta,
            camelot: candCamelot,
            rawKey: rawKey,
            lufs: lufs,
            ucsCategory: ucs,
            relationBadge: badges.joined(separator: " · "),
            score: score
        )
    }

    private nonisolated static func scanCompatibleTracksInternal(
        lib: TroveLibraryHandle,
        currentItemId: String,
        currentBPM: Float?,
        currentKey: String?,
        currentUCS: String?,
        vaultFilter: StageVaultFilter,
        limit: Int
    ) -> (matches: [HarmonicTrackMatch], untaggedPending: [UntaggedAudioCandidate]) {
        let baseCamelot = CamelotCode.parse(currentKey)
        let baseUCSPrefix = ucsPrefix(currentUCS)
        guard currentBPM != nil || baseCamelot != nil || baseUCSPrefix != nil else { return ([], []) }

        // Gather audio candidates across the library (bounded scan, Private Vault excluded)
        let audioExts = ["wav", "aif", "aiff", "flac", "mp3", "m4a", "aac", "ogg", "opus"]
        var candidateIndices: [UInt32] = []
        var seenIdx = Set<UInt32>()

        for ext in audioExts {
            guard let q = lib.runQueryV2(q: vaultFilter.queryArg, ext: ext, sort: "mtime_desc") else { continue }
            let cap = min(q.total, 120)
            for pos in 0..<cap {
                if let idx = q.itemIdx(at: pos), seenIdx.insert(idx).inserted {
                    candidateIndices.append(idx)
                }
                if candidateIndices.count >= 480 { break }
            }
            if candidateIndices.count >= 480 { break }
        }
        guard !candidateIndices.isEmpty else { return ([], []) }

        let metas = lib.itemsCardMetaSlab(itemIndices: candidateIndices, fieldsMask: CardMetaSlabMask.audioSummary)
        var matches: [HarmonicTrackMatch] = []
        var untaggedPending: [UntaggedAudioCandidate] = []

        for (offset, idx) in candidateIndices.enumerated() {
            let meta = offset < metas.count ? metas[offset] : nil
            let id = lib.itemId(itemIdx: idx) ?? ""
            if !currentItemId.isEmpty && id == currentItemId { continue }

            var resolvedBpm = meta?.audioBpm
            var resolvedKey = meta?.audioKey
            var resolvedPath: String? = nil

            // Zero-tag audio MIR fallback: check fast out-of-library TWF3 cache without decoding audio.
            if resolvedBpm == nil || (resolvedKey?.isEmpty ?? true) {
                if let path = lib.originalPath(itemIdx: idx), !path.isEmpty {
                    resolvedPath = path
                    if let cachedMIR = AudioWaveformStore.shared.cachedMIRSummary(assetId: id, filePath: path) {
                        if resolvedBpm == nil { resolvedBpm = cachedMIR.estimatedBPM }
                        if (resolvedKey?.isEmpty ?? true) { resolvedKey = cachedMIR.camelotLabel }
                    } else if untaggedPending.count < 12,
                              !ICloudPlatformService.isDataless(path: path),
                              FileManager.default.fileExists(atPath: path)
                    {
                        let brief = lib.itemBrief(itemIdx: idx)
                        if vaultFilter.isAllowed(brief: brief) {
                            let title = brief?.name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                            untaggedPending.append(UntaggedAudioCandidate(
                                id: id.isEmpty ? path : id,
                                itemIdx: idx,
                                title: title,
                                path: path,
                                lufs: meta?.audioLufs,
                                ucs: meta?.audioUcs,
                                taggedBpm: resolvedBpm,
                                taggedKey: resolvedKey
                            ))
                        }
                    }
                }
            }

            guard resolvedBpm != nil || !(resolvedKey?.isEmpty ?? true) || !(meta?.audioUcs?.isEmpty ?? true) else {
                continue
            }

            let brief = lib.itemBrief(itemIdx: idx)
            guard vaultFilter.isAllowed(brief: brief) else { continue }

            let path = resolvedPath ?? lib.originalPath(itemIdx: idx) ?? ""
            guard !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { continue }

            let title = brief?.name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if let match = evaluateCandidate(
                id: id,
                itemIdx: idx,
                title: title,
                path: path,
                bpm: resolvedBpm,
                rawKey: resolvedKey,
                lufs: meta?.audioLufs,
                ucs: meta?.audioUcs,
                currentBPM: currentBPM,
                baseCamelot: baseCamelot,
                baseUCSPrefix: baseUCSPrefix
            ) {
                matches.append(match)
            }
        }

        matches.sort { a, b in
            if abs(a.score - b.score) > 0.001 { return a.score > b.score }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        return (Array(matches.prefix(limit)), untaggedPending)
    }
}

struct HarmonicCompatibilityStripView: View {
    let libHandle: TroveLibraryHandle?
    let currentItemId: String
    let currentBPM: Float?
    let currentKey: String?
    let currentUCS: String?
    var vaultFilter: StageVaultFilter = .none
    let actionLabel: String
    let onSelectTrack: (HarmonicTrackMatch) -> Void

    @ViewState private var matches: [HarmonicTrackMatch] = []
    @ViewState private var isScanning: Bool = false

    private var currentCamelot: CamelotCode? { CamelotCode.parse(currentKey) }

    private var scanKey: String {
        "\(currentItemId)|\(currentBPM.map { String(format: "%.1f", $0) } ?? "")|\(currentKey ?? "")|\(currentUCS ?? "")|\(vaultFilter.exclusionQuery)|\(vaultFilter.hiddenFolderIds.count)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    TroveL10n.t("audio.harmonic.strip_title", fallback: "谐波兼容推荐 (BPM ±6% · Camelot ±1 / 内外圈 · UCS)"),
                    systemImage: "waveform.path.ecg"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

                if let bpm = currentBPM, bpm > 0 {
                    Text(String(format: "%.0f BPM", bpm))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
                if let cam = currentCamelot {
                    Text(cam.label)
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.purple.opacity(0.16), in: Capsule())
                }
                if let ucs = currentUCS, !ucs.isEmpty {
                    Text(ucs)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.mint.opacity(0.14), in: Capsule())
                }
                Spacer()
                if isScanning {
                    ProgressView().controlSize(.mini)
                }
            }

            if matches.isEmpty {
                Text(
                    (currentBPM == nil && currentCamelot == nil && (currentUCS ?? "").isEmpty)
                        ? TroveL10n.t("audio.harmonic.no_meta", fallback: "当前音频缺少 BPM / Camelot 调性 / UCS 标签，完成声学扫描后将自动推荐兼容曲目")
                        : TroveL10n.t("audio.harmonic.empty", fallback: "当前库中未找到 BPM ±6% 或 Camelot ±1 / 同调兼容音频")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(matches) { m in
                            Button {
                                onSelectTrack(m)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Text(m.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(actionLabel)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    HStack(spacing: 5) {
                                        if let cam = m.camelot {
                                            Text(cam.label)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(.purple)
                                        }
                                        if let bpm = m.bpm {
                                            Text(String(format: "%.0f BPM", bpm))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.cyan)
                                        }
                                        if let lufs = m.lufs {
                                            Text(String(format: "%.1f LUFS", lufs))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.orange)
                                        }
                                        Text(m.relationBadge)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minWidth: 184, maxWidth: 240, alignment: .leading)
                                .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
        .task(id: scanKey) {
            guard let lib = libHandle else {
                matches = []
                return
            }
            isScanning = true
            let id = currentItemId
            let bpm = currentBPM
            let key = currentKey
            let ucs = currentUCS
            let filter = vaultFilter
            let found = await CamelotHarmonicMatcher.scanCompatibleTracks(
                lib: lib,
                currentItemId: id,
                currentBPM: bpm,
                currentKey: key,
                currentUCS: ucs,
                vaultFilter: filter
            )
            guard !Task.isCancelled else { return }
            matches = found
            isScanning = false
        }
    }
}
