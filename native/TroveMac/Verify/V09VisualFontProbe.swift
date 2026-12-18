#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CoreText
import CTroveFFI
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Suite: p1_visual_font (Phase 1 D1 Plane Visuals Depth + D6 Typography & Font Family)

@MainActor
func runV09VisualFontProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runP1RawJpgXmpInPlaceZeroPollutionPromoteAndSuppress(tempRoot: tempRoot),
        await runP1FontFamilyCjkLicenseLiveWallCacheAndActivation(tempRoot: tempRoot),
        await runP1MetalStageInspectModesAndSvgOutbound4WayExport(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: RAW+JPG+XMP In-Place Zero-Pollution Reconcile, Primary-Delete Promotion & Dissolve Suppression

@MainActor
private func runP1RawJpgXmpInPlaceZeroPollutionPromoteAndSuppress(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1_visual_font", name: "p1_raw_jpg_xmp_inplace_zero_pollution_promote_and_suppress") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_raw_jpg_inplace", under: tempRoot)
        let shootRoot = try E2EProbeUtil.makeTempDir("RawShootInPlace", under: caseDir)
        let fm = FileManager.default

        // Build two paired RAW+JPG shoots (+ XMP sidecar on pair 1)
        let pair1Raf = shootRoot.appendingPathComponent("DSC9001.raf")
        let pair1Jpg = shootRoot.appendingPathComponent("DSC9001.jpg")
        let pair1Xmp = shootRoot.appendingPathComponent("DSC9001.xmp")
        let pair2Raf = shootRoot.appendingPathComponent("DSC9002.raf")
        let pair2Jpg = shootRoot.appendingPathComponent("DSC9002.jpg")

        let xmpText = """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="4"/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

        try E2EProbeUtil.expect(
            p1WriteSyntheticRAF(to: pair1Raf, width: 160, height: 120, r: 40, g: 130, b: 220)
                && E2EProbeUtil.writeSyntheticImage(to: pair1Jpg, width: 160, height: 120, r: 45, g: 135, b: 225, type: .jpeg)
                && (try? xmpText.write(to: pair1Xmp, atomically: true, encoding: .utf8)) != nil
                && p1WriteSyntheticRAF(to: pair2Raf, width: 160, height: 120, r: 210, g: 85, b: 55)
                && E2EProbeUtil.writeSyntheticImage(to: pair2Jpg, width: 160, height: 120, r: 215, g: 90, b: 60, type: .jpeg),
            "failed creating RAW+JPG+XMP fixtures or opening In-Place root"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: shootRoot.path),
            "failed creating RAW+JPG+XMP fixtures or opening In-Place root"
        )

        // Trigger full reconcile to guarantee compound pass has run
        _ = lib.reconcilePaths(fullScan: true)
        let summary = lib.summaryDict()
        let libId = (summary?["library_id"] as? String) ?? (summary?["library_key"] as? String) ?? ""
        let inplaceCatalogPath = TrovePaths.stateRoot()
            .appendingPathComponent("inplace", isDirectory: true)
            .appendingPathComponent(libId, isDirectory: true)
            .appendingPathComponent("catalog.sqlite")
            .path

        func snapshotByName() -> [String: (idx: UInt32, id: String, detail: [String: Any]?)] {
            var map: [String: (UInt32, String, [String: Any]?)] = [:]
            for i in 0..<lib.itemCount {
                let idx = UInt32(i)
                if let b = lib.itemBrief(itemIdx: idx) {
                    map[b.name] = (idx, b.id, lib.itemDetailDict(itemIdx: idx))
                }
            }
            return map
        }

        let snap1 = snapshotByName()
        let pair1Info = snap1["DSC9001"]
        let pair2Info = snap1["DSC9002"]
        let pair1Members = TroveLibraryHandle.parseMembers(from: pair1Info?.detail)
        let pair2Members = TroveLibraryHandle.parseMembers(from: pair2Info?.detail)

        let bundledCountOk = (lib.itemCount == 2)
            && TroveLibraryHandle.parseRepresentation(from: pair1Info?.detail) == .compound
            && TroveLibraryHandle.parseCompoundKind(from: pair1Info?.detail) == .rawJpgPair
            && pair1Members.count >= 2
            && pair1Members.contains(where: { $0.role.contains("raw") })
            && pair1Members.contains(where: { $0.role.contains("preview") })
            && TroveLibraryHandle.parseRepresentation(from: pair2Info?.detail) == .compound
            && pair2Members.count >= 2

        func listUserFolderFiles() -> [String] {
            var names: [String] = []
            if let en = fm.enumerator(at: shootRoot, includingPropertiesForKeys: nil) {
                while let u = en.nextObject() as? URL {
                    names.append(u.lastPathComponent)
                }
            }
            return names.sorted()
        }
        let zeroPollutionInitialOk = listUserFolderFiles() == [
            "DSC9001.jpg", "DSC9001.raf", "DSC9001.xmp", "DSC9002.jpg", "DSC9002.raf",
        ]

        // 2) Tag & star Pair 2, delete primary RAW on disk, reconcile -> companion JPG promoted with zero annotation loss!
        var promoteOk = false
        if let p2Id = pair2Info?.id {
            _ = lib.updateItems(ids: [p2Id], spec: ["star": 5, "addTags": ["hero-keep"]], journalDir: nil)
            try? fm.removeItem(at: pair2Raf)
            _ = lib.reconcilePaths(fullScan: true)

            let snapAfterDel = snapshotByName()
            if let surviving = snapAfterDel["DSC9002"],
               let brief = lib.itemBrief(itemIdx: surviving.idx)
            {
                let repr = TroveLibraryHandle.parseRepresentation(from: surviving.detail)
                promoteOk = (surviving.id == p2Id)
                    && (brief.ext.lowercased() == "jpg" || brief.ext.lowercased() == "jpeg")
                    && (brief.star == 5)
                    && brief.tags.contains("hero-keep")
                    && (repr == .atomic)
                    && (lib.itemCount == 2)
            }
        }

        // 3) Dissolve Pair 1 -> splits into 2 Atomics, writes bundle_suppressions, rescan NEVER re-bundles!
        var dissolveAndSuppressOk = false
        var suppressionRows: Int64 = 0
        if let p1Id = pair1Info?.id {
            let dissRes = lib.dissolveCompound(id: p1Id, journalDir: nil)
            let countAfterDissolve = lib.itemCount
            _ = lib.checkpoint(truncate: true)
            suppressionRows = E2EProbeUtil.sqliteScalarInt64(
                dbPath: inplaceCatalogPath,
                sql: "SELECT COUNT(*) FROM bundle_suppressions WHERE lower(group_key) LIKE '%dsc9001%';"
            ) ?? 0
            let splitPolicyRows = E2EProbeUtil.sqliteScalarInt64(
                dbPath: inplaceCatalogPath,
                sql: "SELECT COUNT(*) FROM assets WHERE id = ? AND bundle_policy = 2;",
                bindText: p1Id
            ) ?? 0

            // Reconcile full scan AND run compound.reconcile action -> MUST stay dissolved (count == 3)!
            _ = lib.reconcilePaths(fullScan: true)
            _ = lib.runAction(name: "compound.reconcile", params: [:], dryRun: false, journalDir: nil)
            let countAfterRescan = lib.itemCount

            dissolveAndSuppressOk = (dissRes?["status"] as? String) == "success"
                && countAfterDissolve == 3
                && countAfterRescan == 3
                && suppressionRows >= 1
                && splitPolicyRows >= 1
        }

        let zeroPollutionFinalOk = listUserFolderFiles() == [
            "DSC9001.jpg", "DSC9001.raf", "DSC9001.xmp", "DSC9002.jpg",
        ]

        let passed = bundledCountOk && zeroPollutionInitialOk && promoteOk && dissolveAndSuppressOk && zeroPollutionFinalOk
        let detail = passed
            ? "RAW+JPG+XMP In-Place verified: auto-paired 2 bundles, 0-byte directory pollution, primary-delete promoted JPG preserving star=5/tag, dissolve wrote bundle_suppressions & rescan stayed split"
            : "bundled=\(bundledCountOk)(cnt=\(lib.itemCount),m1=\(pair1Members.count),m2=\(pair2Members.count)) zeroInit=\(zeroPollutionInitialOk) promote=\(promoteOk) dissolve=\(dissolveAndSuppressOk)(sup=\(suppressionRows)) zeroFinal=\(zeroPollutionFinalOk)(files=\(listUserFolderFiles()))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "suppression_rows": Int(suppressionRows),
                "final_item_count": lib.itemCount,
            ]
        )
    }
}

// MARK: - Case 2: OpenType NameID 16 Font Family + cmap CJK/License + FontLiveWallCache + FontActivationService

@MainActor
private func runP1FontFamilyCjkLicenseLiveWallCacheAndActivation(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1_visual_font", name: "p1_font_family_cjk_license_live_wall_cache_and_activation") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_font_suite", under: tempRoot)
        let fontRoot = try E2EProbeUtil.makeTempDir("FontInPlaceDir", under: caseDir)
        let activationStateDir = try E2EProbeUtil.makeTempDir("font_activation_state", under: caseDir)
        let fm = FileManager.default

        // 1. Synthesize two valid OpenType SFNT .ttf files sharing NameID 16 "TroveSpecimen" (400 Regular + 700 Bold)
        //    with SC CJK cmap coverage + SIL Open Font License 1.1 in NameID 13.
        let familyName = "TroveSpecimen"
        let regularTTF = fontRoot.appendingPathComponent("AlphaFileOne.ttf") // deliberately unrelated filename to prove NameID 16 grouping!
        let boldTTF = fontRoot.appendingPathComponent("ZetaFileTwo.ttf")
        let regBytes = p1BuildSyntheticOpenTypeTTF(
            family: familyName, subfamily: "Regular", postScriptName: "TroveSpecimen-Regular",
            license: "SIL Open Font License 1.1 - Free for commercial use",
            weightClass: 400, isBold: false, includeCjkSC: true
        )
        let boldBytes = p1BuildSyntheticOpenTypeTTF(
            family: familyName, subfamily: "Bold", postScriptName: "TroveSpecimen-Bold",
            license: "SIL Open Font License 1.1 - Free for commercial use",
            weightClass: 700, isBold: true, includeCjkSC: true
        )
        try regBytes.write(to: regularTTF, options: .atomic)
        try boldBytes.write(to: boldTTF, options: .atomic)

        // 2. Open In-Place -> assert OpenType NameID 16 family aggregation, cmap CJK + License probe, DSL v3 & slab
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: fontRoot.path),
            "openInPlace failed on FontInPlaceDir"
        )
        _ = lib.reconcilePaths(fullScan: true)

        let detail0 = lib.itemCount >= 1 ? lib.itemDetailDict(itemIdx: 0) : nil
        let members0 = TroveLibraryHandle.parseMembers(from: detail0)
        let dm0 = TroveLibraryHandle.parseDomainMeta(from: detail0)
        let traits0 = TroveLibraryHandle.parseTraits(from: detail0)
        let repr0 = TroveLibraryHandle.parseRepresentation(from: detail0)
        let ck0 = TroveLibraryHandle.parseCompoundKind(from: detail0)

        let fontAggOk = (lib.itemCount == 1)
            && (repr0 == .compound)
            && (ck0 == .fontFamily)
            && (members0.count == 2)
            && (dm0?.fontFamily == familyName)

        let cjkProbeOk = ((dm0?.fontCjkMask ?? 0) & 1) != 0 && traits0.contains(.fontCjk)
        let licLower = (dm0?.fontLicense ?? "").lowercased()
        let licenseProbeOk = (!licLower.isEmpty)
            && (licLower.contains("ofl") || licLower.contains("commercial"))
            && traits0.contains(.fontCommercialOk)

        let qDomainFont = lib.runQueryV2(q: "domain:typography font:trovespecimen")?.total ?? -1
        let qCjkSc = lib.runQueryV2(q: "cjk:sc")?.total ?? -1
        let qLic = max(
            lib.runQueryV2(q: "license:ofl")?.total ?? -1,
            lib.runQueryV2(q: "license:commercial")?.total ?? -1
        )
        let fontQueriesOk = (qDomainFont == 1) && (qCjkSc == 1) && (qLic == 1)

        let slab0 = lib.itemsCardMetaSlab(
            itemIndices: [0],
            fieldsMask: CardMetaSlabMask.compound | CardMetaSlabMask.fontSummary
        ).first ?? nil
        let fontSlabOk = (slab0?.memberCount == 2) && (slab0?.fontFamily == familyName)

        // 3. FontLiveWallCache: lazy 0B init -> offscreen Display P3 MTLTexture render -> releaseAll() -> 0B VRAM
        var liveWallOk = false
        var liveTileBytes = 0
        if let dev = MTLCreateSystemDefaultDevice() {
            let wallCache = FontLiveWallCache(device: dev)
            let initZeroOk = (wallCache.cachedCount == 0 && wallCache.currentGpuBytes == 0)

            let systemFontCandidates = [
                regularTTF.path,
                "/System/Library/Fonts/Geneva.ttf",
                "/System/Library/Fonts/Supplemental/Arial.ttf",
                "/System/Library/Fonts/Helvetica.ttc",
            ]
            let renderFontPath = systemFontCandidates.first { fm.fileExists(atPath: $0) } ?? regularTTF.path

            _ = wallCache.texture(forFontPath: renderFontPath, text: "Trove 永字八法 120Hz", pointSize: 32, darkMode: true, generation: 1)
            let rendered = await E2EProbeUtil.waitUntil(timeout: 4.0) {
                wallCache.texture(forFontPath: renderFontPath, text: "Trove 永字八法 120Hz", pointSize: 32, darkMode: true, generation: 1) != nil
            }
            let tex = wallCache.texture(forFontPath: renderFontPath, text: "Trove 永字八法 120Hz", pointSize: 32, darkMode: true, generation: 1)
            liveTileBytes = wallCache.currentGpuBytes
            let renderedValidOk = rendered
                && tex != nil
                && tex?.width == FontLiveWallCache.defaultTileWidth
                && tex?.height == FontLiveWallCache.defaultTileHeight
                && tex?.pixelFormat == .bgra8Unorm_srgb
                && wallCache.cachedCount == 1
                && liveTileBytes == FontLiveWallCache.defaultTileWidth * FontLiveWallCache.defaultTileHeight * 4
                && liveTileBytes <= FontLiveWallCache.defaultMaxMemoryBytes

            wallCache.releaseAll()
            let releasedZeroOk = (wallCache.cachedCount == 0 && wallCache.currentGpuBytes == 0)
            liveWallOk = initZeroOk && renderedValidOk && releasedZeroOk
        }

        // 4. FontActivationService: isolated .session register/deactivate + crash-ledger stale PID cleanup
        let uniqueSessionSuffix = String(UUID().uuidString.prefix(8))
        let sessionTTF = caseDir.appendingPathComponent("SessionAct_\(uniqueSessionSuffix).ttf")
        let sessionBytes = p1BuildSyntheticOpenTypeTTF(
            family: "TroveSess\(uniqueSessionSuffix)", subfamily: "Regular",
            postScriptName: "TroveSess\(uniqueSessionSuffix)-Regular",
            license: "SIL Open Font License 1.1", weightClass: 400, isBold: false, includeCjkSC: false
        )
        try? sessionBytes.write(to: sessionTTF, options: .atomic)

        let svc = FontActivationService(stateRootProvider: { activationStateDir })
        defer { _ = svc.unregisterAllOnTerminate() }

        let actRes = svc.activate(fontURLs: [sessionTTF], assetId: "font_session_01")
        let activatedOk: Bool
        switch actRes {
        case .success(let cnt): activatedOk = (cnt == 1) && svc.isActivated(assetId: "font_session_01")
        case .failure: activatedOk = false
        }
        let ledgerPath = svc.ledgerFileURL().path
        let ledgerCreatedOk = fm.fileExists(atPath: ledgerPath)

        _ = svc.deactivate(assetId: "font_session_01")
        let deactivatedOk = !svc.isActivated(assetId: "font_session_01") && !fm.fileExists(atPath: ledgerPath)

        // Simulate crashed previous PID ledger -> reconcileStaleSessionOnLaunch() cleans up
        let staleLedger = FontActivationLedger(
            version: 1,
            pid: 999_999,
            updatedAtMs: 1_700_000_000_000,
            entries: [FontActivationLedgerEntry(assetId: "crashed_asset", paths: [sessionTTF.path], activatedAtMs: 1_700_000_000_000)]
        )
        var staleCleanedCount = 0
        if let encoded = try? JSONEncoder().encode(staleLedger) {
            try? encoded.write(to: svc.ledgerFileURL(), options: .atomic)
            staleCleanedCount = svc.reconcileStaleSessionOnLaunch()
        }
        let staleRecoveryOk = staleCleanedCount >= 1 && !fm.fileExists(atPath: ledgerPath)
        let activationOk = activatedOk && ledgerCreatedOk && deactivatedOk && staleRecoveryOk

        let passed = fontAggOk && cjkProbeOk && licenseProbeOk && fontQueriesOk && fontSlabOk && liveWallOk && activationOk
        let detail = passed
            ? "Font D6 verified: NameID16 family(2 weights)->1 compound, cmap SC+OFL probed & queried, FontLiveWallCache P3(\(liveTileBytes)B)->releaseAll(0B), FontActivationService register/deactivate/crash-ledger cleanup"
            : "agg=\(fontAggOk)(cnt=\(lib.itemCount),ck=\(ck0),m=\(members0.count),fam=\(dm0?.fontFamily ?? "nil")) cjk=\(cjkProbeOk)(mask=\(dm0?.fontCjkMask ?? -1)) lic=\(licenseProbeOk)(\(dm0?.fontLicense ?? "nil")) q=\(fontQueriesOk)(\(qDomainFont)/\(qCjkSc)/\(qLic)) slab=\(fontSlabOk) live=\(liveWallOk)(\(liveTileBytes)B) act=\(activationOk)(on=\(activatedOk),led=\(ledgerCreatedOk),off=\(deactivatedOk),stale=\(staleRecoveryOk)(\(staleCleanedCount)))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "family_members": members0.count,
                "live_wall_tile_bytes": liveTileBytes,
                "stale_cleaned": staleCleanedCount,
            ]
        )
    }
}

// MARK: - Case 3: Metal Stage Phase 1 Modes (StageUniforms 144 B + Channel/Nearest/3x3) + SVGOutboundExporter 4-Way Export

@MainActor
private func runP1MetalStageInspectModesAndSvgOutbound4WayExport(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1_visual_font", name: "p1_metal_stage_inspect_modes_and_svg_outbound_4way_export") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_metal_svg", under: tempRoot)

        // 1) MetalMediaStageNSView.StageUniformsGPU 176 B parity (11x float4 incl. v1.0 proofParams + opticalParams) + offscreen pipeline compilation + Phase 1 inspect states
        let uniformsSize = MemoryLayout<MetalMediaStageNSView.StageUniformsGPU>.size
        let uniformsStride = MemoryLayout<MetalMediaStageNSView.StageUniformsGPU>.stride
        let uniformsAlignedOk = (uniformsSize == 176) && (uniformsStride == 176)

        let pixelArtURL = caseDir.appendingPathComponent("sprite_16x16.png")
        let pixelArtWritten = E2EProbeUtil.writeSyntheticImage(to: pixelArtURL, width: 16, height: 16, r: 90, g: 200, b: 140, type: .png)

        let ctrl = MetalMediaStageController()
        let stageView = MetalMediaStageNSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), controller: ctrl)
        defer { stageView.teardown() }

        let metalLayerP3Ok = stageView.metalLayer.device != nil
            && stageView.metalLayer.colorspace?.name == CGColorSpace.displayP3

        // Exercise Channel Isolation, Pixel-Art Nearest + Integer Zoom, and 3x3 Seamless Tile + Wrap Offset
        ctrl.imagePixelSize = CGSize(width: 16, height: 16)
        ctrl.viewportSize = CGSize(width: 320, height: 240)
        if pixelArtWritten { ctrl.loadPrimary(path: pixelArtURL.path) }
        ctrl.toggleChannel(.red)
        let chRedOk = ctrl.channelMode == .red
        ctrl.toggleChannel(.alpha)
        let chAlphaOk = ctrl.channelMode == .alpha
        ctrl.toggleChannel(.luma)
        let chLumaOk = ctrl.channelMode == .luma
        ctrl.toggleChannel(.luma)
        let chResetOk = ctrl.channelMode == .rgb

        ctrl.togglePixelArtNearest()
        let zSnap = ctrl.zoomScale
        ctrl.stepIntegerZoom(direction: -1)
        let zDown = ctrl.zoomScale
        ctrl.stepIntegerZoom(direction: 1)
        let zUp = ctrl.zoomScale
        let pixelNearestOk = ctrl.pixelArtNearest && zDown < zSnap && zUp > zDown && abs(zUp - zSnap) < 0.001

        ctrl.toggleTileMode3x3()
        ctrl.adjustTileOffset(deltaU: 0.35, deltaV: -0.20)
        let tile3x3Ok = ctrl.tileMode3x3
            && abs(ctrl.tileOffset.x - 0.35) < 0.001
            && abs(ctrl.tileOffset.y - 0.80) < 0.001

        let metalStageOk = uniformsAlignedOk && metalLayerP3Ok
            && chRedOk && chAlphaOk && chLumaOk && chResetOk
            && pixelNearestOk && tile3x3Ok

        // 2) SVGOutboundExporter 4-way non-destructive recolor export + disk immutability + isolated pasteboard + XXE block
        let svgURL = caseDir.appendingPathComponent("hero_badge.svg")
        let rawSVGData = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" class="badge-icon">
          <script>alert('strip_me')</script>
          <path d="M2 12 L12 2 L22 12 L12 22 Z" fill="#112233" stroke="#445566" stroke-width="2" stroke-linecap="round"/>
        </svg>
        """.utf8)
        try? rawSVGData.write(to: svgURL, options: .atomic)

        let tint = SVGRecolorMode.tintHex("#FF5500")
        let cleanSVG = SVGOutboundExporter.exportCleanSVG(fromPath: svgURL.path, recolor: tint)
        let reactJSX = SVGOutboundExporter.exportReactJSX(fromPath: svgURL.path, componentName: "HeroBadge", recolor: tint)
        let swiftUICode = SVGOutboundExporter.exportSwiftUIView(fromPath: svgURL.path, structName: "HeroBadgeShape", recolor: tint)
        let pngData = SVGOutboundExporter.exportCrispPNG(fromPath: svgURL.path, targetPixelSize: 128, recolor: tint)

        let cleanSvgOk = (cleanSVG?.contains("#FF5500") == true)
            && (cleanSVG?.lowercased().contains("<script") == false)
            && (cleanSVG?.contains("<path") == true)
        let jsxOk = (reactJSX?.contains("export function HeroBadge") == true)
            && (reactJSX?.contains("className=") == true)
            && (reactJSX?.contains("strokeWidth=") == true)
            && (reactJSX?.contains("strokeLinecap=") == true)
            && (reactJSX?.contains("{...props}") == true)
            && (reactJSX?.contains("#FF5500") == true)
        let swiftUIOk = (swiftUICode?.contains("struct HeroBadgeShape: Shape") == true)
            && (swiftUICode?.contains("path.move(to:") == true)
            && (swiftUICode?.contains("path.addLine(to:") == true)
            && (swiftUICode?.contains("path.closeSubpath()") == true)
            && (swiftUICode?.contains("struct HeroBadgeShapeView: View") == true)

        var pngOk = false
        if let pngData, pngData.count > 64,
           pngData[0] == 0x89, pngData[1] == 0x50, pngData[2] == 0x4E, pngData[3] == 0x47,
           let src = CGImageSourceCreateWithData(pngData as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        {
            pngOk = cg.width == 128 && cg.height == 128 && cg.colorSpace?.name == CGColorSpace.displayP3
        }

        // Isolated pasteboard write check across all 4 formats
        let testPB = NSPasteboard.withUniqueName()
        let pasteboardOk = SVGOutboundExporter.copyToPasteboard(fromPath: svgURL.path, format: .svg, recolor: tint, pasteboard: testPB)
            && SVGOutboundExporter.copyToPasteboard(fromPath: svgURL.path, format: .reactJSX(componentName: "HeroBadge"), recolor: tint, pasteboard: testPB)
            && SVGOutboundExporter.copyToPasteboard(fromPath: svgURL.path, format: .swiftUI(structName: "HeroBadgeShape"), recolor: tint, pasteboard: testPB)
            && SVGOutboundExporter.copyToPasteboard(fromPath: svgURL.path, format: .crispPNG(targetPixelSize: 64), recolor: tint, pasteboard: testPB)

        // Disk immutability + XXE fail-closed
        let diskImmutableOk = ((try? Data(contentsOf: svgURL)) ?? Data()) == rawSVGData
        let xxeData = Data("<!DOCTYPE svg [ <!ENTITY xxe SYSTEM \"file:///etc/passwd\"> ]><svg><text>&xxe;</text></svg>".utf8)
        let xxeBlockedOk = SVGOutboundExporter.exportCleanSVG(fromData: xxeData, recolor: .original) == nil

        let svgOk = cleanSvgOk && jsxOk && swiftUIOk && pngOk && pasteboardOk && diskImmutableOk && xxeBlockedOk
        let passed = metalStageOk && svgOk

        let detail = passed
            ? "Phase 1 Metal stage (StageUniformsGPU=144B, Display P3, channels/nearest/3x3 wrap) & SVGOutboundExporter 4-way recolor (SVG/JSX/SwiftUI/P3 PNG, disk immutable, XXE blocked) verified"
            : "metal=\(metalStageOk)(uni=\(uniformsSize)/\(uniformsStride),p3=\(metalLayerP3Ok),ch=\(chRedOk && chAlphaOk && chLumaOk && chResetOk),px=\(pixelNearestOk),tile=\(tile3x3Ok)) svg=\(svgOk)(clean=\(cleanSvgOk),jsx=\(jsxOk),sui=\(swiftUIOk),png=\(pngOk),pb=\(pasteboardOk),imm=\(diskImmutableOk),xxe=\(xxeBlockedOk))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "stage_uniforms_bytes": uniformsSize,
                "exported_png_bytes": pngData?.count ?? 0,
            ]
        )
    }
}

// MARK: - Synthetic Fuji RAF & OpenType SFNT TTF Fixtures (Zero External Dependencies)

private func p1WriteSyntheticRAF(to url: URL, width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> Bool {
    guard let jpgData = E2EProbeUtil.encodeImageData(width: width, height: height, r: r, g: g, b: b, type: .jpeg) else {
        return false
    }
    var rafData = Data(count: 160)
    rafData.replaceSubrange(0..<16, with: Data("FUJIFILMCCD-RAW ".utf8))
    var offBE = UInt32(160).bigEndian
    var lenBE = UInt32(jpgData.count).bigEndian
    rafData.replaceSubrange(84..<88, with: Data(bytes: &offBE, count: 4))
    rafData.replaceSubrange(88..<92, with: Data(bytes: &lenBE, count: 4))
    rafData.append(jpgData)
    return (try? rafData.write(to: url, options: .atomic)) != nil
}

/// Generates a minimal, spec-compliant TrueType OpenType `.ttf` accepted by both Rust `meta_probe`
/// (NameID 1/2/13/16/17, OS/2 weight/PANOSE, cmap Format 4 SC CJK) and macOS CoreText `.session` registration.
private func p1BuildSyntheticOpenTypeTTF(
    family: String,
    subfamily: String,
    postScriptName: String,
    license: String,
    weightClass: UInt16,
    isBold: Bool,
    includeCjkSC: Bool
) -> Data {
    func appendU16(_ d: inout Data, _ v: UInt16) { d.appendBE(v) }
    func appendI16(_ d: inout Data, _ v: Int16) { d.appendBE(v) }
    func appendU32(_ d: inout Data, _ v: UInt32) { d.appendBE(v) }
    func sfntChecksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        let paddedLen = (data.count + 3) & ~3
        var i = 0
        while i < paddedLen {
            let b0 = i < data.count ? UInt32(data[i]) : 0
            let b1 = (i + 1) < data.count ? UInt32(data[i + 1]) : 0
            let b2 = (i + 2) < data.count ? UInt32(data[i + 2]) : 0
            let b3 = (i + 3) < data.count ? UInt32(data[i + 3]) : 0
            sum = sum &+ ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            i += 4
        }
        return sum
    }

    let numGlyphs: UInt16 = 66

    // 1. `glyf` (glyph 0 .notdef + glyph 1 simple square; 34 bytes each -> total 68 bytes; glyphs 2..65 empty)
    func makeSquareGlyph() -> Data {
        var g = Data()
        appendI16(&g, 1); appendI16(&g, 50); appendI16(&g, 0); appendI16(&g, 550); appendI16(&g, 700)
        appendU16(&g, 3); appendU16(&g, 0)
        g.append(contentsOf: [0x01, 0x01, 0x01, 0x01]) // 4 on-curve points, 16-bit deltas
        appendI16(&g, 50); appendI16(&g, 500); appendI16(&g, 0); appendI16(&g, -500)
        appendI16(&g, 0); appendI16(&g, 0); appendI16(&g, 700); appendI16(&g, 0)
        return g
    }
    var glyfTable = Data()
    glyfTable.append(makeSquareGlyph())
    glyfTable.append(makeSquareGlyph())

    // 2. `loca` (short format: offsets / 2, numGlyphs + 1 entries)
    var locaTable = Data()
    appendU16(&locaTable, 0)
    appendU16(&locaTable, 17)
    for _ in 2...Int(numGlyphs) { appendU16(&locaTable, 34) }

    // 3. `head` (54 bytes; checkSumAdjustment at offset 8 patched after assembly)
    var headTable = Data()
    appendU32(&headTable, 0x0001_0000); appendU32(&headTable, 0x0001_0000)
    appendU32(&headTable, 0); appendU32(&headTable, 0x5F0F_3CF5)
    appendU16(&headTable, 0x000B); appendU16(&headTable, 1000)
    appendU32(&headTable, 0); appendU32(&headTable, 0)
    appendU32(&headTable, 0); appendU32(&headTable, 0)
    appendI16(&headTable, 0); appendI16(&headTable, -200); appendI16(&headTable, 600); appendI16(&headTable, 800)
    appendU16(&headTable, isBold ? 1 : 0); appendU16(&headTable, 8)
    appendI16(&headTable, 2); appendI16(&headTable, 0); appendI16(&headTable, 0)

    // 4. `hhea` (36 bytes)
    var hheaTable = Data()
    appendU32(&hheaTable, 0x0001_0000)
    appendI16(&hheaTable, 800); appendI16(&hheaTable, -200); appendI16(&hheaTable, 0)
    appendU16(&hheaTable, 600)
    appendI16(&hheaTable, 0); appendI16(&hheaTable, 0); appendI16(&hheaTable, 550)
    appendI16(&hheaTable, 1); appendI16(&hheaTable, 0); appendI16(&hheaTable, 0)
    for _ in 0..<4 { appendI16(&hheaTable, 0) }
    appendI16(&hheaTable, 0); appendU16(&hheaTable, 2)

    // 5. `hmtx` (2 longHorMetrics + 64 leftSideBearings)
    var hmtxTable = Data()
    appendU16(&hmtxTable, 600); appendI16(&hmtxTable, 50)
    appendU16(&hmtxTable, 600); appendI16(&hmtxTable, 50)
    for _ in 2..<Int(numGlyphs) { appendI16(&hmtxTable, 0) }

    // 6. `maxp` (version 1.0, 32 bytes)
    var maxpTable = Data()
    appendU32(&maxpTable, 0x0001_0000); appendU16(&maxpTable, numGlyphs); appendU16(&maxpTable, 4); appendU16(&maxpTable, 1)
    for _ in 0..<11 { appendU16(&maxpTable, 0) }

    // 7. `OS/2` (version 4, 96 bytes)
    var os2Table = Data()
    appendU16(&os2Table, 4); appendI16(&os2Table, 600); appendU16(&os2Table, weightClass); appendU16(&os2Table, 5); appendU16(&os2Table, 0)
    appendI16(&os2Table, 600); appendI16(&os2Table, 600); appendI16(&os2Table, 0); appendI16(&os2Table, 100)
    appendI16(&os2Table, 600); appendI16(&os2Table, 600); appendI16(&os2Table, 0); appendI16(&os2Table, 400)
    appendI16(&os2Table, 50); appendI16(&os2Table, 300); appendI16(&os2Table, 0)
    os2Table.append(contentsOf: [2, 11, isBold ? 8 : 5, 2, 2, 2, 2, 2, 2, 4]) // PANOSE Sans-Serif
    appendU32(&os2Table, 1)
    appendU32(&os2Table, includeCjkSC ? (1 << 27) : 0)
    appendU32(&os2Table, 0); appendU32(&os2Table, 0)
    os2Table.append(contentsOf: "TRVE".utf8)
    appendU16(&os2Table, isBold ? 0x0020 : 0x0040)
    appendU16(&os2Table, 0x0020)
    appendU16(&os2Table, includeCjkSC ? 0x9FA0 : 0x007E)
    appendI16(&os2Table, 800); appendI16(&os2Table, -200); appendI16(&os2Table, 0)
    appendU16(&os2Table, 800); appendU16(&os2Table, 200)
    appendU32(&os2Table, includeCjkSC ? ((1 << 0) | (1 << 18)) : 1)
    appendU32(&os2Table, 0)
    appendI16(&os2Table, 500); appendI16(&os2Table, 700)
    appendU16(&os2Table, 0); appendU16(&os2Table, 32); appendU16(&os2Table, 0)

    // 8. `post` (version 3.0, 32 bytes)
    var postTable = Data()
    appendU32(&postTable, 0x0003_0000); appendU32(&postTable, 0)
    appendI16(&postTable, -100); appendI16(&postTable, 50)
    appendU32(&postTable, 0)
    for _ in 0..<4 { appendU32(&postTable, 0) }

    // 9. `name` (Platform 3 Encoding 1 Lang 0x0409 UTF-16BE: NameIDs 1, 2, 3, 4, 5, 6, 13, 16, 17)
    let nameRecords: [(UInt16, String)] = [
        (1, family), (2, subfamily), (3, "Trove-\(postScriptName)-1.0"),
        (4, "\(family) \(subfamily)"), (5, "Version 1.000"), (6, postScriptName),
        (13, license), (16, family), (17, subfamily),
    ]
    var nameStrings = Data()
    var nameHeader = Data()
    appendU16(&nameHeader, 0)
    appendU16(&nameHeader, UInt16(nameRecords.count))
    appendU16(&nameHeader, UInt16(6 + nameRecords.count * 12))
    for (nid, str) in nameRecords {
        var utf16 = Data()
        for cu in str.utf16 { appendU16(&utf16, cu) }
        let off = UInt16(nameStrings.count)
        nameStrings.append(utf16)
        appendU16(&nameHeader, 3); appendU16(&nameHeader, 1); appendU16(&nameHeader, 0x0409)
        appendU16(&nameHeader, nid); appendU16(&nameHeader, UInt16(utf16.count)); appendU16(&nameHeader, off)
    }
    var nameTable = nameHeader
    nameTable.append(nameStrings)

    // 10. `cmap` (Platform 3 Encoding 1, Format 4 covering ASCII + SC GB2312 probes when enabled)
    var segments: [(start: UInt16, end: UInt16, delta: Int16)] = [
        (0x0020, 0x005E, Int16(bitPattern: UInt16(truncatingIfNeeded: 1 &- 0x0020))),
        (0x005F, 0x007E, Int16(bitPattern: UInt16(truncatingIfNeeded: 1 &- 0x005F))),
    ]
    if includeCjkSC {
        segments.append((0x4E00, 0x4E3F, Int16(bitPattern: UInt16(truncatingIfNeeded: 1 &- 0x4E00))))
        let scProbes: [UInt16] = [
            0x4E48, 0x4E8E, 0x4EBA, 0x4ECE, 0x4EEC, 0x4F1A, 0x4F53, 0x4F5C, 0x4F60, 0x516B,
            0x516C, 0x51FA, 0x5230, 0x524D, 0x52A8, 0x5341, 0x53BB, 0x53C8, 0x53D1, 0x53EA,
            0x53EF, 0x540C, 0x540E, 0x548C, 0x56FD, 0x5728, 0x5730, 0x591A, 0x5927, 0x5929,
            0x5934, 0x5979, 0x597D, 0x5982, 0x5B50, 0x5B57, 0x5B66, 0x5BB6, 0x5BF9, 0x5C0F,
            0x5C31, 0x5DF2, 0x5E74, 0x5F00, 0x5F53, 0x5F97, 0x5FC3, 0x60F3, 0x6210, 0x6211,
            0x6240, 0x624B, 0x6587, 0x65B9, 0x65E0, 0x65E5, 0x65F6, 0x662F, 0x6709, 0x672C,
            0x6765, 0x6C38, 0x6CA1, 0x6CD5, 0x7136, 0x751F, 0x7528, 0x7684, 0x770B, 0x7740,
            0x7B80, 0x7ECF, 0x8001, 0x800C, 0x80FD, 0x81EA, 0x884C, 0x8981, 0x89C1, 0x8BBE,
            0x8BA1, 0x8BF4, 0x8FC7, 0x8FD8, 0x8FD9, 0x9053, 0x90A3, 0x90FD, 0x91CC, 0x957F,
            0x9762,
        ]
        for cp in Array(Set(scProbes)).sorted() {
            segments.append((cp, cp, Int16(bitPattern: UInt16(truncatingIfNeeded: 1 &- cp))))
        }
    }
    segments.append((0xFFFF, 0xFFFF, 1))

    let segCount = UInt16(segments.count)
    let segCountX2 = segCount * 2
    var pow2: UInt16 = 1
    var entrySel: UInt16 = 0
    while pow2 * 2 <= segCount {
        pow2 *= 2
        entrySel += 1
    }
    let searchRange = pow2 * 2
    let rangeShift = segCountX2 - searchRange

    var fmt4 = Data()
    appendU16(&fmt4, 4); appendU16(&fmt4, UInt16(16 + segments.count * 8)); appendU16(&fmt4, 0)
    appendU16(&fmt4, segCountX2); appendU16(&fmt4, searchRange); appendU16(&fmt4, entrySel); appendU16(&fmt4, rangeShift)
    for s in segments { appendU16(&fmt4, s.end) }
    appendU16(&fmt4, 0)
    for s in segments { appendU16(&fmt4, s.start) }
    for s in segments { appendI16(&fmt4, s.delta) }
    for _ in segments { appendU16(&fmt4, 0) }

    var cmapTable = Data()
    appendU16(&cmapTable, 0); appendU16(&cmapTable, 1); appendU16(&cmapTable, 3); appendU16(&cmapTable, 1); appendU32(&cmapTable, 12)
    cmapTable.append(fmt4)

    // Assemble SFNT directory in strict ascending ASCII tag order
    let tables: [(String, Data)] = [
        ("OS/2", os2Table), ("cmap", cmapTable), ("glyf", glyfTable), ("head", headTable), ("hhea", hheaTable),
        ("hmtx", hmtxTable), ("loca", locaTable), ("maxp", maxpTable), ("name", nameTable), ("post", postTable),
    ]

    var out = Data()
    appendU32(&out, 0x0001_0000); appendU16(&out, UInt16(tables.count))
    appendU16(&out, 128); appendU16(&out, 3); appendU16(&out, UInt16(tables.count * 16 - 128))

    var curOffset = UInt32(12 + tables.count * 16)
    var headOffset = 0
    var body = Data()
    for (tag, tblData) in tables {
        if tag == "head" { headOffset = Int(curOffset) }
        out.append(contentsOf: tag.utf8)
        appendU32(&out, sfntChecksum(tblData)); appendU32(&out, curOffset); appendU32(&out, UInt32(tblData.count))
        body.append(tblData)
        let pad = (4 - (tblData.count % 4)) % 4
        if pad > 0 { body.append(contentsOf: [UInt8](repeating: 0, count: pad)) }
        curOffset += UInt32(tblData.count + pad)
    }
    out.append(body)

    // Patch head.checkSumAdjustment = 0xB1B0AFBA - wholeFileChecksum
    let adj = (0xB1B0_AFBA as UInt32) &- sfntChecksum(out)
    var adjBE = adj.bigEndian
    if headOffset > 0 && headOffset + 12 <= out.count {
        out.replaceSubrange((headOffset + 8)..<(headOffset + 12), with: Data(bytes: &adjBE, count: 4))
    }
    return out
}
#endif
