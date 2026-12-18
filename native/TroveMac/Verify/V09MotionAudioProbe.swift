#if TROVE_VERIFY
import AppKit
import AVFoundation
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: p2_motion_audio (Phase 2 D2 Motion/Video & D3 Audio/Sound)

@MainActor
func runV09MotionAudioProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runP2DynamicCompoundAggregationAndAntiFalsePositive(tempRoot: tempRoot),
        await runP2AudioWaveformDualStateUcsBpmKeyAndRegionExport(tempRoot: tempRoot),
        await runP2SandboxedWebPolicyAndOutOfBundleRuntimes(tempRoot: tempRoot),
        await runP2AudioIntelligencePrivacyGuards(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: P3 Image Sequence (frame_count=6) + EXIF Burst Anti-False-Positive + P7 Equal-Duration Stems

@MainActor
private func runP2DynamicCompoundAggregationAndAntiFalsePositive(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p2_motion_audio", name: "p2_dynamic_compound_aggregation_and_anti_false_positive") {
        let caseDir = try E2EProbeUtil.makeTempDir("p2_compound_motion_audio", under: tempRoot)
        let rootDir = try E2EProbeUtil.makeTempDir("MotionAudioCompoundInPlace", under: caseDir)
        let seqDir = try E2EProbeUtil.makeTempDir("vfx_frames", under: rootDir)
        let burstDir = try E2EProbeUtil.makeTempDir("photo_shoot", under: rootDir)
        let stemsDir = try E2EProbeUtil.makeTempDir("stems_mix", under: rootDir)

        // 1) Synthesize P3 image sequence: render_0001..0006.png (no camera EXIF, uniform 128x96)
        for frame in 1...6 {
            let name = String(format: "render_%04d.png", frame)
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: seqDir.appendingPathComponent(name),
                    width: 128, height: 96,
                    r: UInt8(30 + frame * 25), g: UInt8(80 + frame * 15), b: 210,
                    type: .png
                ),
                "failed writing sequence frame \(name)"
            )
        }

        // 2) Synthesize camera EXIF burst JPG sequence (non-IMG_ stem in non-seq folder, WITH Make/Model EXIF)
        //    Must NEVER be falsely aggregated by P3!
        for shot in 1...6 {
            let name = String(format: "street_%04d.jpg", shot)
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticExifJPEG(
                    to: burstDir.appendingPathComponent(name),
                    width: 128, height: 96,
                    r: UInt8(190 - shot * 12), g: UInt8(100 + shot * 10), b: 75,
                    make: "Sony", model: "ILCE-7M4", quality: 0.9
                ),
                "failed writing EXIF burst frame \(name)"
            )
        }

        // 3) Synthesize P7 equal-duration Stems (song_full + song_drums + song_bass, all 2.0s)
        //    + unequal-duration distractors (mismatch_full 2.0s + mismatch_drums 5.0s -> must NOT bundle)
        let stemSpecs: [(String, Double, Double)] = [
            ("song_full.wav", 2.0, 220.0),
            ("song_drums.wav", 2.0, 110.0),
            ("song_bass.wav", 2.0, 82.4),
            ("mismatch_full.wav", 2.0, 330.0),
            ("mismatch_drums.wav", 5.0, 165.0),
        ]
        for (fname, dur, freq) in stemSpecs {
            try E2EProbeUtil.writeSyntheticWAV(
                to: stemsDir.appendingPathComponent(fname),
                sampleRate: 44_100, durationSeconds: dur, frequencyHz: freq
            )
        }

        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: rootDir)

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: rootDir.path),
            "openInPlace failed: \(TroveLibraryHandle.lastError()?.displayText ?? "unknown")"
        )
        _ = lib.reconcilePaths(fullScan: true)

        struct ItemSnap {
            let idx: UInt32
            let id: String
            let name: String
            let ext: String
            let relPath: String
            let detail: [String: Any]?
            let repr: AssetRepresentation
            let compoundKind: CompoundKind
            let members: [AssetMemberRecord]
            let traits: AssetTraits
            let frameCount: Int
        }

        var items: [ItemSnap] = []
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let brief = lib.itemBrief(itemIdx: idx) else { continue }
            let detail = lib.itemDetailDict(itemIdx: idx)
            let relPath = (detail?["relPath"] as? String)
                ?? (detail?["rel_path"] as? String)
                ?? (detail?["path"] as? String)
                ?? brief.name
            let fc = ((detail?["frameCount"] as? NSNumber) ?? (detail?["frame_count"] as? NSNumber))?.intValue ?? 1
            items.append(ItemSnap(
                idx: idx, id: brief.id, name: brief.name, ext: brief.ext.lowercased(),
                relPath: relPath, detail: detail,
                repr: TroveLibraryHandle.parseRepresentation(from: detail),
                compoundKind: TroveLibraryHandle.parseCompoundKind(from: detail),
                members: TroveLibraryHandle.parseMembers(from: detail),
                traits: TroveLibraryHandle.parseTraits(from: detail),
                frameCount: fc
            ))
        }

        // Verify P3 Image Sequence: render_0001..0006.png -> 1 compound with frame_count=6 & 6 ordered frame members
        let seqItems = items.filter { $0.relPath.lowercased().contains("vfx_frames") || $0.name.lowercased().hasPrefix("render_") }
        let seqItem = seqItems.first
        let seqFrameIndices = (seqItem?.members ?? []).compactMap(\.frameIndex).sorted()
        let seqAllFrameRoles = !(seqItem?.members.isEmpty ?? true)
            && (seqItem?.members.allSatisfy { $0.role.lowercased() == "frame" } ?? false)
        let p3SeqOk = (seqItems.count == 1)
            && (seqItem?.repr == .compound)
            && (seqItem?.compoundKind == .imageSequence)
            && (seqItem?.members.count == 6)
            && (seqItem?.frameCount == 6)
            && seqAllFrameRoles
            && (seqFrameIndices == [1, 2, 3, 4, 5, 6])
            && (seqItem?.traits.contains(.imageSequence) == true)

        // Verify Camera EXIF Burst anti-false-positive: all 6 street_0001..0006.jpg stay separate Atomics
        let burstItems = items.filter { $0.relPath.lowercased().contains("photo_shoot") || $0.name.lowercased().hasPrefix("street_") }
        let antiBurstOk = (burstItems.count == 6)
            && burstItems.allSatisfy { $0.repr == .atomic && $0.compoundKind == .none }

        // Verify P7 Equal-Duration Audio Stems: song_full + song_drums + song_bass -> 1 AudioStems compound
        let songItems = items.filter { $0.name.lowercased().hasPrefix("song_") }
        let songItem = songItems.first
        let songRoles = Set((songItem?.members ?? []).map { $0.role.lowercased() })
        let songPrimaryIsFull = (songItem?.members.first(where: \.isPrimary)?.relPath.lowercased().hasSuffix("song_full.wav") == true)
            || (songItem?.name.lowercased() == "song_full")
        let p7StemsOk = (songItems.count == 1)
            && (songItem?.repr == .compound)
            && (songItem?.compoundKind == .audioStems)
            && (songItem?.members.count == 3)
            && songPrimaryIsFull
            && songRoles.contains("drums")
            && songRoles.contains("bass")
            && (songItem?.traits.contains(.audioStems) == true)

        // Verify P7 Unequal-Duration Distractors: mismatch_full (2s) + mismatch_drums (5s) stay 2 Atomics
        let mismatchItems = items.filter { $0.name.lowercased().hasPrefix("mismatch_") }
        let p7MismatchGuardOk = (mismatchItems.count == 2)
            && mismatchItems.allSatisfy { $0.repr == .atomic && $0.compoundKind == .none }

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: rootDir)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 17)

        let passed = p3SeqOk && antiBurstOk && p7StemsOk && p7MismatchGuardOk && zeroPollutionOk
        let detail = passed
            ? "P3 image_sequence(frame_count=6, 6 members) auto-bundled, 6 EXIF Sony burst JPGs unbundled, P7 equal-dur 3-stem song_* auto-bundled (primary=song_full), unequal-dur mismatch_* unbundled, 0-byte In-Place pollution"
            : "p3=\(p3SeqOk)(cnt=\(seqItems.count),fc=\(seqItem?.frameCount ?? -1),m=\(seqItem?.members.count ?? 0),ck=\(String(describing: seqItem?.compoundKind)),fi=\(seqFrameIndices)) burst=\(antiBurstOk)(cnt=\(burstItems.count)) p7=\(p7StemsOk)(cnt=\(songItems.count),m=\(songItem?.members.count ?? 0),ck=\(String(describing: songItem?.compoundKind)),roles=\(songRoles.sorted()),primFull=\(songPrimaryIsFull)) mismatch=\(p7MismatchGuardOk)(cnt=\(mismatchItems.count)) zeroPol=\(zeroPollutionOk)(before=\(filesBefore.count),after=\(filesAfter.count))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "total_items": lib.itemCount,
                "seq_frame_count": seqItem?.frameCount ?? 0,
                "burst_atomic_count": burstItems.count,
                "stem_member_count": songItem?.members.count ?? 0,
                "mismatch_atomic_count": mismatchItems.count,
            ]
        )
    }
}

// MARK: - Case 2: 144-Window >512 KiB BWF/WAV Waveform, UCS/Camelot/BPM DSL, Dual-State Store & I..O Zero-Pollution Export

@MainActor
private func runP2AudioWaveformDualStateUcsBpmKeyAndRegionExport(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p2_motion_audio", name: "p2_audio_waveform_dual_state_ucs_bpm_key_and_region_export") {
        let caseDir = try E2EProbeUtil.makeTempDir("p2_audio_bwf_ucs", under: tempRoot)
        let audioRoot = try E2EProbeUtil.makeTempDir("AudioInPlaceRoot", under: caseDir)
        let fm = FileManager.default

        // 1) Synthesize >512 KiB BWF/WAV (8.0s @ 44.1kHz mono PCM = 705,600 B > 524,288 B):
        //    Quiet first 6s (amp 0.10), loud burst in final 2s AFTER 512 KiB mark (amp 0.94),
        //    carrying BWF `bext` + `iXML` + `acid` (128 BPM) + `LIST/INFO` (Am -> Camelot 8A) + UCS v8.2 filename.
        let heroWavURL = audioRoot.appendingPathComponent("EXPLDsgn_TroveLab_DeepSubImpact.wav")
        let secondWavURL = audioRoot.appendingPathComponent("WTHRWind_TroveLab_NightBreeze.wav")
        try p2WriteSyntheticBWF_WAV(
            to: heroWavURL, sampleRate: 44_100, durationSeconds: 8.0,
            bpm: 128.0, musicalKey: "Am", ucsCatId: "EXPLDsgn",
            ucsCategory: "EXPLOSIONS", ucsSubCategory: "DESIGNED", tailBurstAfterSec: 6.0
        )
        try p2WriteSyntheticBWF_WAV(
            to: secondWavURL, sampleRate: 44_100, durationSeconds: 2.0,
            bpm: 90.0, musicalKey: "C", ucsCatId: "WTHRWind",
            ucsCategory: "WEATHER", ucsSubCategory: "WIND", tailBurstAfterSec: nil
        )

        let heroFileBytes = ((try? fm.attributesOfItem(atPath: heroWavURL.path)[.size]) as? NSNumber)?.intValue ?? 0
        let heroOver512KiB = heroFileBytes > 512 * 1024
        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: audioRoot)

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: audioRoot.path),
            "openInPlace failed: \(TroveLibraryHandle.lastError()?.displayText ?? "unknown")"
        )
        _ = lib.reconcilePaths(fullScan: true)
        _ = lib.checkpoint(truncate: true)

        let summary = lib.summaryDict()
        let libId = (summary?["library_id"] as? String) ?? (summary?["library_key"] as? String) ?? ""
        let catalogPath = TrovePaths.stateRoot()
            .appendingPathComponent("inplace", isDirectory: true)
            .appendingPathComponent(libId, isDirectory: true)
            .appendingPathComponent("catalog.sqlite")
            .path

        var heroIdx: UInt32? = nil
        var heroId = ""
        var heroDetail: [String: Any]? = nil
        var secondId = ""
        var secondDetail: [String: Any]? = nil

        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let brief = lib.itemBrief(itemIdx: idx) else { continue }
            let det = lib.itemDetailDict(itemIdx: idx)
            if brief.name.lowercased().contains("expldsgn") {
                heroIdx = idx
                heroId = brief.id
                heroDetail = det
            } else if brief.name.lowercased().contains("wthrwind") {
                secondId = brief.id
                secondDetail = det
            }
        }

        // 2) Verify full-length 144-window waveform persisted in `audio_waveforms` (covering tail > 512 KiB)
        let storedPeaksData = heroId.isEmpty
            ? nil
            : E2EProbeUtil.sqliteScalarBlob(dbPath: catalogPath, sql: "SELECT peaks FROM audio_waveforms WHERE asset_id = ?;", bindText: heroId)
        let storedPeaks = storedPeaksData.map { [UInt8]($0) } ?? []
        let storedHeadMax: UInt8 = storedPeaks.prefix(90).max() ?? 0
        let storedTailMax: UInt8 = storedPeaks.suffix(24).max() ?? 0
        let fullLength144Ok = heroOver512KiB
            && (storedPeaks.count == 144)
            && (storedTailMax > 0)
            && (storedTailMax > storedHeadMax)

        // 3) Verify UCS v8.2 + Camelot Key + BPM domain metadata, card_meta_slab bit 3, and DSL queries/sorting
        let heroDM = TroveLibraryHandle.parseDomainMeta(from: heroDetail)
        let secondDM = TroveLibraryHandle.parseDomainMeta(from: secondDetail)
        let metaProbeOk = abs((heroDM?.audioBpm ?? 0) - 128.0) < 0.5
            && abs((secondDM?.audioBpm ?? 0) - 90.0) < 0.5
            && (heroDM?.audioKey?.uppercased() == "8A")
            && (secondDM?.audioKey?.uppercased() == "8B")
            && (heroDM?.audioUcsCat?.lowercased().contains("expl") == true)

        let slabMeta = heroIdx.flatMap {
            lib.itemsCardMetaSlab(itemIndices: [$0], fieldsMask: CardMetaSlabMask.audioSummary).first ?? nil
        }
        let slabPeaks64 = slabMeta?.audioPeaks ?? []
        let slabAudioOk = (slabMeta != nil)
            && abs(Double(slabMeta?.audioBpm ?? 0) - 128.0) < 0.5
            && (slabMeta?.audioKey?.uppercased() == "8A")
            && (slabMeta?.audioUcs?.lowercased().contains("expl") == true)
            && (slabPeaks64.count == 64)
            && ((slabPeaks64.suffix(12).max() ?? 0) > (slabPeaks64.prefix(36).max() ?? 0))

        let qBpmHigh = lib.runQueryV2(q: "bpm>=120")?.total ?? -1
        let qBpmLow = lib.runQueryV2(q: "bpm<=100")?.total ?? -1
        let qKeyCamelot = lib.runQueryV2(q: "key:8A")?.total ?? -1
        let qKeyStandard = lib.runQueryV2(q: "key:Am")?.total ?? -1
        let qUcs = lib.runQueryV2(q: "ucs:expl")?.total ?? -1

        let descFirstId = lib.runQueryV2(sort: "bpm_desc")?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.id }
        let ascFirstId = lib.runQueryV2(sort: "bpm_asc")?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.id }
        let dslQueryOk = (qBpmHigh == 1) && (qBpmLow == 1) && (qKeyCamelot == 1)
            && (qKeyStandard == 1) && (qUcs == 1)
            && (descFirstId == heroId) && (ascFirstId == secondId)

        // 4) Verify AudioWaveformStore dual-state (writable reuses slab cachedPeaks; read-only writes to STATE_DIR/thumbcache/waveforms/)
        let wfStore = AudioWaveformStore.shared
        let wfCacheDir = wfStore.waveformsCacheDir().resolvingSymlinksInPath().standardizedFileURL
        let stateRootURL = TrovePaths.stateRoot().resolvingSymlinksInPath().standardizedFileURL
        let wfCacheInStateDirOk = wfCacheDir.path.hasPrefix(stateRootURL.path)
            && wfCacheDir.path.lowercased().contains("waveforms")

        let writablePeaks = await wfStore.loadPeaks(
            assetId: heroId, filePath: heroWavURL.path, barCount: 64, cachedPeaks: slabPeaks64, isWritable: true
        )
        let writableStoreOk = !slabPeaks64.isEmpty && (writablePeaks == slabPeaks64)

        let roAssetId = "ro_probe_\(UUID().uuidString.prefix(8))"
        let readOnlyPeaks = await wfStore.loadPeaks(
            assetId: roAssetId, filePath: heroWavURL.path, barCount: 144, cachedPeaks: nil, isWritable: false
        )
        let roHeadMax: UInt8 = readOnlyPeaks.prefix(90).max() ?? 0
        let roTailMax: UInt8 = readOnlyPeaks.suffix(24).max() ?? 0
        let readOnlyPeaksSecond = await wfStore.loadPeaks(
            assetId: roAssetId, filePath: heroWavURL.path, barCount: 144, cachedPeaks: nil, isWritable: false
        )
        let readOnlyStoreOk = wfCacheInStateDirOk
            && (readOnlyPeaks.count == 144)
            && (roTailMax > 0)
            && (roTailMax > roHeadMax)
            && (readOnlyPeaksSecond == readOnlyPeaks)

        // 5) Verify AmbientAudioEngine.shared.exportSelectedRegionWAV writes ONLY to temporaryDirectory & 0-byte In-Place pollution
        let audioEngine = AmbientAudioEngine.shared
        audioEngine.play(assetId: heroId, title: "EXPLDsgn_TroveLab_DeepSubImpact", path: heroWavURL.path, stems: [])
        defer { audioEngine.stop() }

        var exportRegionOk = false
        var exportedDurationSec = 0.0
        var exportedBytes = 0
        var exportErrorText = ""
        do {
            let exportedURL = try await audioEngine.exportSelectedRegionWAV(inSec: 1.0, outSec: 3.0)
            defer { try? fm.removeItem(at: exportedURL) }
            let canonExport = exportedURL.resolvingSymlinksInPath().standardizedFileURL
            let canonTemp = fm.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            let canonAudioRoot = audioRoot.resolvingSymlinksInPath().standardizedFileURL

            let inTempOnly = canonExport.path.hasPrefix(canonTemp.path)
                && !canonExport.path.hasPrefix(canonAudioRoot.path)
            let rawHead = (try? Data(contentsOf: exportedURL)) ?? Data()
            exportedBytes = rawHead.count
            let riffWaveHeaderOk = rawHead.count > 44
                && String(data: rawHead.prefix(4), encoding: .ascii) == "RIFF"
                && String(data: rawHead.subdata(in: 8..<12), encoding: .ascii) == "WAVE"
            if let af = try? AVAudioFile(forReading: exportedURL) {
                exportedDurationSec = Double(af.length) / af.processingFormat.sampleRate
            }
            exportRegionOk = inTempOnly && riffWaveHeaderOk && abs(exportedDurationSec - 2.0) < 0.25
        } catch {
            exportErrorText = error.localizedDescription
        }

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: audioRoot)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 2)

        let passed = fullLength144Ok && metaProbeOk && slabAudioOk && dslQueryOk
            && writableStoreOk && readOnlyStoreOk && exportRegionOk && zeroPollutionOk

        let detail = passed
            ? "BWF/WAV (\(heroFileBytes)B >512KiB) verified: 144-window full-length peaks (headMax=\(storedHeadMax), tailMax=\(storedTailMax)), UCS/Camelot(8A/8B)/BPM(128/90) probed + DSL/sort + slab64 OK, AudioWaveformStore writable/RO dual-state OK, I..O WAV slice (\(String(format: "%.2f", exportedDurationSec))s, \(exportedBytes)B) temp-only with 0-byte In-Place pollution"
            : "wf144=\(fullLength144Ok)(sz=\(heroFileBytes),len=\(storedPeaks.count),h=\(storedHeadMax),t=\(storedTailMax)) meta=\(metaProbeOk)(bpm=\(String(describing: heroDM?.audioBpm))/\(String(describing: secondDM?.audioBpm)),key=\(heroDM?.audioKey ?? "nil")/\(secondDM?.audioKey ?? "nil"),ucs=\(heroDM?.audioUcsCat ?? "nil")) slab=\(slabAudioOk)(pk=\(slabPeaks64.count)) dsl=\(dslQueryOk)(hi=\(qBpmHigh),lo=\(qBpmLow),k8a=\(qKeyCamelot),kAm=\(qKeyStandard),ucs=\(qUcs),desc=\(descFirstId == heroId),asc=\(ascFirstId == secondId)) wfW=\(writableStoreOk) wfRO=\(readOnlyStoreOk)(dir=\(wfCacheInStateDirOk),len=\(readOnlyPeaks.count),h=\(roHeadMax),t=\(roTailMax)) slice=\(exportRegionOk)(dur=\(exportedDurationSec),sz=\(exportedBytes),err=\(exportErrorText)) zeroPol=\(zeroPollutionOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "hero_wav_bytes": heroFileBytes,
                "stored_peaks_len": storedPeaks.count,
                "stored_head_max": Int(storedHeadMax),
                "stored_tail_max": Int(storedTailMax),
                "slab_peaks_len": slabPeaks64.count,
                "exported_slice_bytes": exportedBytes,
            ]
        )
    }
}

// MARK: - Case 3: SandboxedWebPolicy Hard Network Block + Out-of-Bundle STATE_DIR/runtimes/

@MainActor
private func runP2SandboxedWebPolicyAndOutOfBundleRuntimes(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p2_motion_audio", name: "p2_sandboxed_web_policy_and_out_of_bundle_runtimes") {
        // 1) Verify staticCSP & interactiveCSP both enforce `connect-src 'none'`
        let normStatic = SandboxedWebPolicy.staticCSP.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).lowercased()
        let normInteractive = SandboxedWebPolicy.interactiveCSP.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).lowercased()
        let cspConnectNoneOk = normStatic.contains("connect-src 'none'")
            && normInteractive.contains("connect-src 'none'")

        // 2) Verify blockedNetworkRuleJSON is valid WKContentRuleList JSON blocking http/https/ws/wss/ftp/file
        //    while allowing internal `trove-sandbox://` scheme
        var blockPatterns: [(regex: NSRegularExpression, pattern: String)] = []
        var validRuleJSON = false
        if let data = SandboxedWebPolicy.blockedNetworkRuleJSON.data(using: .utf8),
           let rules = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
           !rules.isEmpty
        {
            validRuleJSON = true
            for rule in rules {
                guard let action = rule["action"] as? [String: Any],
                      (action["type"] as? String)?.lowercased() == "block",
                      let trigger = rule["trigger"] as? [String: Any],
                      let filter = trigger["url-filter"] as? String,
                      !filter.isEmpty
                else { continue }
                let caseSensitive = (trigger["url-filter-is-case-sensitive"] as? Bool) ?? false
                let opts: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
                if let rx = try? NSRegularExpression(pattern: filter, options: opts) {
                    blockPatterns.append((rx, filter))
                }
            }
        }

        func matchesBlockRule(_ urlString: String) -> Bool {
            let range = NSRange(location: 0, length: (urlString as NSString).length)
            return blockPatterns.contains { $0.regex.firstMatch(in: urlString, options: [], range: range) != nil }
        }

        let forbiddenSamples: [(scheme: String, url: String)] = [
            ("http", "http://example.com/payload.js"),
            ("https", "https://cdn.example.com/lottie.min.js"),
            ("ws", "ws://127.0.0.1:9000/socket"),
            ("wss", "wss://realtime.example.com/ws"),
            ("ftp", "ftp://files.example.com/data.bin"),
            ("file", "file:///etc/passwd"),
        ]
        let unblockedSchemes = forbiddenSamples.filter { !matchesBlockRule($0.url) }.map(\.scheme)
        let sandboxAllowed = !matchesBlockRule("trove-sandbox://asset/randtok123/index.html")
        let rulesOk = validRuleJSON && !blockPatterns.isEmpty && unblockedSchemes.isEmpty && sandboxAllowed

        // 3) Verify AIModelManager.runtimesRootDir lives out-of-library at `<STATE_DIR>/runtimes/`
        //    and zero third-party web runtimes are embedded inside the main bundle
        let runtimesDir = AIModelManager.runtimesRootDir.resolvingSymlinksInPath().standardizedFileURL
        let expectedRuntimesDir = TrovePaths.stateRoot()
            .appendingPathComponent("runtimes", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let runtimesOutOfBundleOk = (runtimesDir.path == expectedRuntimesDir.path)
            && FileManager.default.fileExists(atPath: runtimesDir.path)
            && !runtimesDir.path.hasPrefix(Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path)

        var bundledThirdPartyScripts: [String] = []
        if let resURL = Bundle.main.resourceURL,
           let en = FileManager.default.enumerator(at: resURL, includingPropertiesForKeys: nil)
        {
            while let u = en.nextObject() as? URL {
                let low = u.lastPathComponent.lowercased()
                if low.contains("lottie") || low.contains("rive") || low.hasSuffix(".wasm") {
                    bundledThirdPartyScripts.append(u.lastPathComponent)
                }
            }
        }
        let zeroBundledRuntimesOk = bundledThirdPartyScripts.isEmpty

        let passed = cspConnectNoneOk && rulesOk && runtimesOutOfBundleOk && zeroBundledRuntimesOk
        let detail = passed
            ? "SandboxedWebPolicy verified (static+interactive CSP connect-src 'none', 6/6 schemes http/https/ws/wss/ftp/file blocked, trove-sandbox allowed); runtimesRootDir=\(runtimesDir.path) strictly in STATE_DIR/runtimes/ with 0 bundled runtimes"
            : "csp=\(cspConnectNoneOk) rules=\(rulesOk)(json=\(validRuleJSON),cnt=\(blockPatterns.count),unblocked=\(unblockedSchemes),sandboxAllowed=\(sandboxAllowed)) runtimes=\(runtimesOutOfBundleOk)(actual=\(runtimesDir.path),expected=\(expectedRuntimesDir.path)) zeroBundle=\(zeroBundledRuntimesOk)(\(bundledThirdPartyScripts))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "block_rule_count": blockPatterns.count,
                "unblocked_scheme_count": unblockedSchemes.count,
                "bundled_runtime_count": bundledThirdPartyScripts.count,
            ]
        )
    }
}

// MARK: - Case 4: On-Device AudioIntelligence Privacy Guards (Zero-Processing Fail-Closed)

@MainActor
private func runP2AudioIntelligencePrivacyGuards(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p2_motion_audio", name: "p2_audio_intelligence_privacy_guards") {
        let caseDir = try E2EProbeUtil.makeTempDir("p2_audio_ai_privacy", under: tempRoot)
        let sampleWav = caseDir.appendingPathComponent("privacy_guard_sample.wav")
        try E2EProbeUtil.writeSyntheticWAV(to: sampleWav, sampleRate: 16_000, durationSeconds: 1.0, frequencyHz: 440.0)

        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: caseDir)

        // 1) Verify full truth table of `AudioIntelligence.isIndexingPermitted(aiPrivacy:folderAllowed:)`
        let permAllow = AudioIntelligence.isIndexingPermitted(aiPrivacy: 0, folderAllowed: true)
        let permDenyFolder = AudioIntelligence.isIndexingPermitted(aiPrivacy: 0, folderAllowed: false)
        let permDenyPrivacy1 = AudioIntelligence.isIndexingPermitted(aiPrivacy: 1, folderAllowed: true)
        let permDenyPrivacy2 = AudioIntelligence.isIndexingPermitted(aiPrivacy: 2, folderAllowed: true)
        let permDenyBoth = AudioIntelligence.isIndexingPermitted(aiPrivacy: 1, folderAllowed: false)
        let permDenyNegative = AudioIntelligence.isIndexingPermitted(aiPrivacy: -1, folderAllowed: true)
        let truthTableOk = permAllow && !permDenyFolder && !permDenyPrivacy1
            && !permDenyPrivacy2 && !permDenyBoth && !permDenyNegative

        // 2) Verify zero-processing fail-closed returns [] whenever aiPrivacy != 0 OR folderAllowed == false
        let denyCases: [(privacy: Int, folderAllowed: Bool)] = [
            (1, true), (2, true), (0, false), (1, false), (-1, true),
        ]

        let tGuard = CFAbsoluteTimeGetCurrent()
        var transcribeBlockedAllEmpty = true
        var classifyBlockedAllEmpty = true
        for dc in denyCases {
            let segs = await AudioIntelligence.transcribeOnDeviceIfAllowed(
                audioPath: sampleWav.path, aiPrivacy: dc.privacy,
                folderAllowed: dc.folderAllowed, locale: Locale(identifier: "en_US")
            )
            if !segs.isEmpty { transcribeBlockedAllEmpty = false }
            let tags = await AudioIntelligence.classifyAudioIfAllowed(
                audioPath: sampleWav.path, aiPrivacy: dc.privacy, folderAllowed: dc.folderAllowed
            )
            if !tags.isEmpty { classifyBlockedAllEmpty = false }
        }
        let guardElapsedMs = (CFAbsoluteTimeGetCurrent() - tGuard) * 1000.0

        // 3) Verify TranscriptSegment Codable value contract
        let sampleSeg = TranscriptSegment(startSec: 1.25, endSec: 2.75, text: "Trove on-device check")
        var segmentCodableOk = false
        if let enc = try? JSONEncoder().encode(sampleSeg),
           let dec = try? JSONDecoder().decode(TranscriptSegment.self, from: enc)
        {
            segmentCodableOk = (dec == sampleSeg)
        }

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: caseDir)
        let zeroSideEffectOk = (filesBefore == filesAfter)

        let passed = truthTableOk && transcribeBlockedAllEmpty && classifyBlockedAllEmpty
            && segmentCodableOk && zeroSideEffectOk
        let detail = passed
            ? "AudioIntelligence privacy guards verified: isIndexingPermitted 6/6 truth table OK, transcribe/classify returned [] across all 5 denied modes in \(String(format: "%.2f", guardElapsedMs))ms with 0 disk side-effects"
            : "truth=\(truthTableOk)(allow=\(permAllow),noFld=\(permDenyFolder),p1=\(permDenyPrivacy1),p2=\(permDenyPrivacy2),both=\(permDenyBoth),neg=\(permDenyNegative)) trEmpty=\(transcribeBlockedAllEmpty) clEmpty=\(classifyBlockedAllEmpty) elapsed=\(String(format: "%.1f", guardElapsedMs))ms segCodable=\(segmentCodableOk) zeroSide=\(zeroSideEffectOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "deny_cases_tested": denyCases.count,
                "guard_elapsed_ms": (guardElapsedMs * 1000.0).rounded() / 1000.0,
            ]
        )
    }
}

// MARK: - Synthetic BWF/WAV Fixture Helper

private func p2WriteSyntheticBWF_WAV(
    to url: URL,
    sampleRate: UInt32,
    durationSeconds: Double,
    bpm: Double,
    musicalKey: String,
    ucsCatId: String,
    ucsCategory: String,
    ucsSubCategory: String,
    tailBurstAfterSec: Double?
) throws {
    let channels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let sampleCount = Int(Double(sampleRate) * durationSeconds)
    let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
    let blockAlign = channels * (bitsPerSample / 8)

    func makeChunk(id: String, payload: Data) -> Data {
        var c = Data()
        c.append(contentsOf: id.utf8.prefix(4))
        c.appendLE(UInt32(payload.count))
        c.append(payload)
        if (payload.count & 1) == 1 { c.append(0) }
        return c
    }

    func fixedASCII(_ s: String, length: Int) -> Data {
        var d = Data(s.utf8.prefix(length))
        if d.count < length { d.append(Data(count: length - d.count)) }
        return d
    }

    // 1) `fmt ` chunk (16 B)
    var fmtPayload = Data()
    fmtPayload.appendLE(UInt16(1))
    fmtPayload.appendLE(channels)
    fmtPayload.appendLE(sampleRate)
    fmtPayload.appendLE(byteRate)
    fmtPayload.appendLE(blockAlign)
    fmtPayload.appendLE(bitsPerSample)
    let fmtChunk = makeChunk(id: "fmt ", payload: fmtPayload)

    // 2) `bext` chunk (Broadcast Wave Format v1, 602 B)
    var bextPayload = Data()
    bextPayload.append(fixedASCII("CatID=\(ucsCatId) BPM=\(Int(bpm.rounded())) Key=\(musicalKey) TroveVerify BWF", length: 256))
    bextPayload.append(fixedASCII("TroveVerify", length: 32))
    bextPayload.append(fixedASCII("TRV-P2-BWF-0001", length: 32))
    bextPayload.append(fixedASCII("2026-12-01", length: 10))
    bextPayload.append(fixedASCII("12:00:00", length: 8))
    bextPayload.appendLE(UInt32(0)) // TimeReferenceLow
    bextPayload.appendLE(UInt32(0)) // TimeReferenceHigh
    bextPayload.appendLE(UInt16(1)) // Version = 1
    bextPayload.append(Data(count: 64))   // UMID
    bextPayload.append(Data(count: 190))  // Reserved
    let bextChunk = makeChunk(id: "bext", payload: bextPayload)

    // 3) `iXML` chunk carrying UCS v8.2 + BPM + Key
    let ixmlStr = """
    <?xml version="1.0" encoding="UTF-8"?>
    <BWFXML>
      <IXML_VERSION>1.5</IXML_VERSION>
      <PROJECT>TroveVerify</PROJECT>
      <UCS>
        <CatID>\(ucsCatId)</CatID>
        <Category>\(ucsCategory)</Category>
        <SubCategory>\(ucsSubCategory)</SubCategory>
      </UCS>
      <USER>
        <CATID>\(ucsCatId)</CATID>
        <CATEGORY>\(ucsCategory)</CATEGORY>
        <SUBCATEGORY>\(ucsSubCategory)</SUBCATEGORY>
        <BPM>\(Int(bpm.rounded()))</BPM>
        <KEY>\(musicalKey)</KEY>
      </USER>
    </BWFXML>
    """
    let ixmlChunk = makeChunk(id: "iXML", payload: Data(ixmlStr.utf8))

    // 4) `acid` chunk (24 B) carrying tempo
    var acidPayload = Data()
    acidPayload.appendLE(UInt32(0))
    acidPayload.appendLE(UInt16(0))
    acidPayload.appendLE(UInt16(0))
    acidPayload.appendFloatLE(0.0)
    acidPayload.appendLE(UInt32(16))
    acidPayload.appendLE(UInt16(4))
    acidPayload.appendLE(UInt16(4))
    acidPayload.appendFloatLE(Float(bpm))
    let acidChunk = makeChunk(id: "acid", payload: acidPayload)

    // 5) `LIST` (`INFO`) chunk with INAM/IGNR/IBPM/IKEY/ICMT
    func makeInfoSubchunk(tag: String, value: String) -> Data {
        var payload = Data(value.utf8)
        payload.append(0)
        return makeChunk(id: tag, payload: payload)
    }
    var listPayload = Data("INFO".utf8)
    listPayload.append(makeInfoSubchunk(tag: "INAM", value: "\(ucsCatId) Synthetic Audio"))
    listPayload.append(makeInfoSubchunk(tag: "IGNR", value: ucsCategory))
    listPayload.append(makeInfoSubchunk(tag: "IBPM", value: "\(Int(bpm.rounded()))"))
    listPayload.append(makeInfoSubchunk(tag: "IKEY", value: musicalKey))
    listPayload.append(makeInfoSubchunk(tag: "ICMT", value: "CatID:\(ucsCatId) BPM:\(Int(bpm.rounded())) Key:\(musicalKey)"))
    let listChunk = makeChunk(id: "LIST", payload: listPayload)

    // 6) `data` chunk (PCM samples; optional loud tail burst past 512 KiB mark)
    var pcmData = Data()
    pcmData.reserveCapacity(sampleCount * 2)
    for i in 0..<sampleCount {
        let t = Double(i) / Double(sampleRate)
        let amp: Double = tailBurstAfterSec.map { (t >= $0) ? 0.94 : 0.10 } ?? 0.65
        let sample = sin(2.0 * .pi * 440.0 * t) * amp
        let pcm = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
        pcmData.appendLE(pcm)
    }
    let dataChunk = makeChunk(id: "data", payload: pcmData)

    // Assemble complete RIFF WAVE container
    let bodySize = fmtChunk.count + bextChunk.count + ixmlChunk.count + acidChunk.count + listChunk.count + dataChunk.count
    var wav = Data()
    wav.reserveCapacity(12 + bodySize)
    wav.append(contentsOf: "RIFF".utf8)
    wav.appendLE(UInt32(4 + bodySize))
    wav.append(contentsOf: "WAVE".utf8)
    wav.append(fmtChunk)
    wav.append(bextChunk)
    wav.append(ixmlChunk)
    wav.append(acidChunk)
    wav.append(listChunk)
    wav.append(dataChunk)

    try wav.write(to: url, options: .atomic)
}
#endif
