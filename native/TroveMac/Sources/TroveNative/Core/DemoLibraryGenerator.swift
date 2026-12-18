import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - On-Demand 24-Item Multimodal Demo Library Synthesizer (< 1.5 MiB, 0 Bundle Bloat)

/// Synthesizes a real 24-item multimodal `.trovelib` showcase library purely in code
/// (CoreGraphics Display P3, CoreText, AVAssetWriter H.264/AAC, binary glTF 2.0 `.glb`,
/// inline virtual assets, a Schema v4 spatial moodboard with edges, and a 3-step visual trail).
/// Runs completely off the main thread in < 3 seconds with zero app-bundle size inflation.
enum DemoLibraryGenerator {
    struct GenerationResult: Sendable, Equatable {
        let libraryURL: URL
        let itemCount: Int
        let totalBytes: Int64
        let elapsedSeconds: Double
        let reusedExisting: Bool
    }

    enum GeneratorError: LocalizedError {
        case failedToCreateLibrary
        case failedToOpenLibrary
        case failedToImportAssets

        var errorDescription: String? {
            switch self {
            case .failedToCreateLibrary:
                return TroveL10n.t("demo.err.create", fallback: "无法在临时目录创建演示素材库。")
            case .failedToOpenLibrary:
                return TroveL10n.t("demo.err.open", fallback: "演示素材库已创建但未能打开。")
            case .failedToImportAssets:
                return TroveL10n.t("demo.err.import", fallback: "演示素材写入不完整，请重试。")
            }
        }
    }

    static let expectedItemCount: Int = 24
    private static let demoVersionStamp = "v1_0_0_r2"

    static func demoLibraryURL(isEnglish: Bool) -> URL {
        let langTag = isEnglish ? "en" : "zh"
        let bundleName = isEnglish ? "Trove Studio Demo.trovelib" : "Trove 灵感演示库.trovelib"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("trove-demo-\(demoVersionStamp)-\(langTag)", isDirectory: true)
            .appendingPathComponent(bundleName, isDirectory: true)
    }

    static var defaultDemoLibraryURL: URL {
        demoLibraryURL(isEnglish: TroveL10n.isEnglish)
    }

    static func isDemoLibraryPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return path.contains("/trove-demo-")
    }

    /// Generates (or reuses a valid cached) 24-item `.trovelib` in `temporaryDirectory`
    /// and opens it directly in the active window session.
    @MainActor
    static func openBuiltInDemoLibrary(
        in appState: AppState,
        forceRegenerate: Bool = false,
        onFinished: ((Result<GenerationResult, Error>) -> Void)? = nil
    ) {
        let isEnglish = TroveL10n.isEnglish
        let targetURL = demoLibraryURL(isEnglish: isEnglish)
        let cacheDir = TrovePaths.indexCacheDir().path
        Task {
            do {
                let res = try await Task.detached(priority: .userInitiated) {
                    try await ensureDemoLibrary(
                        at: targetURL,
                        cacheDir: cacheDir,
                        isEnglish: isEnglish,
                        forceRegenerate: forceRegenerate
                    )
                }.value
                await MainActor.run {
                    appState.openLibrary(path: res.libraryURL.path) { opened in
                        if opened {
                            TroveHaptics.perform(.snapAlignment)
                            appState.showToast(
                                TroveL10n.f(
                                    "demo.toast.ready_short",
                                    fallback: "演示库已就绪（%d 项）· 空格检视 · C 比稿",
                                    res.itemCount
                                ),
                                severity: .success
                            )
                            onFinished?(.success(res))
                        } else {
                            onFinished?(.failure(GeneratorError.failedToOpenLibrary))
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    appState.showToast(error.localizedDescription, severity: .warning)
                    onFinished?(.failure(error))
                }
            }
        }
    }

    /// Pure off-main synthesis entry point; also suitable for automated verification probes.
    static func ensureDemoLibrary(
        at targetURL: URL? = nil,
        cacheDir: String? = nil,
        isEnglish: Bool = false,
        forceRegenerate: Bool = false
    ) async throws -> GenerationResult {
        let targetURL = targetURL ?? demoLibraryURL(isEnglish: isEnglish)
        let start = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default
        let resolvedCacheDir = cacheDir ?? TrovePaths.indexCacheDir().path

        if !forceRegenerate,
           let probe = TroveLibraryHandle.probeLibrary(path: targetURL.path),
           probe.exists,
           probe.kind == .troveManaged,
           (probe.itemCount ?? 0) >= expectedItemCount
        {
            let bytes = directorySizeBytes(at: targetURL)
            return GenerationResult(
                libraryURL: targetURL,
                itemCount: probe.itemCount ?? expectedItemCount,
                totalBytes: bytes,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - start,
                reusedExisting: true
            )
        }

        let parentDir = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetURL.path) {
            try? fm.removeItem(at: targetURL)
        }

        let libDisplayName = isEnglish ? "Trove Studio Demo" : "Trove 灵感演示库"
        guard let createRes = TroveLibraryHandle.createManagedLibrary(path: targetURL.path, name: libDisplayName),
              FFIJSON.isSuccess(createRes)
        else {
            throw GeneratorError.failedToCreateLibrary
        }

        guard let lib = TroveLibraryHandle(path: targetURL.path, cacheDir: resolvedCacheDir) else {
            throw GeneratorError.failedToOpenLibrary
        }

        let stagingDir = parentDir.appendingPathComponent("staging_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // 1. Create 3 curated folders
        let fStills = extractCreatedId(
            lib.runAction(
                name: "folder.create",
                params: ["name": isEnglish ? "Lighting & Stills" : "光影摄影"],
                dryRun: false,
                journalDir: nil
            )
        )
        let fMotion3D = extractCreatedId(
            lib.runAction(
                name: "folder.create",
                params: ["name": isEnglish ? "Motion, Audio & 3D" : "动态、音频与 3D"],
                dryRun: false,
                journalDir: nil
            )
        )
        let fDesign = extractCreatedId(
            lib.runAction(
                name: "folder.create",
                params: ["name": isEnglish ? "Palettes & Notes" : "配色与笔记"],
                dryRun: false,
                journalDir: nil
            )
        )

        // 2. Synthesize 12 Display P3 editorial & reference images (fully localized EN/ZH tags & notes)
        let stillSpecs: [(file: String, w: Int, h: Int, style: StillStyle, tags: [String], star: Int, note: String)] = [
            (
                "01_Golden_Monolith_P3.jpg", 640, 800, .goldenMonolith,
                isEnglish ? ["Display P3", "Architecture", "Warm"] : ["Display P3", "建筑光影", "暖调"],
                5,
                isEnglish ? "Warm Display P3 architectural lighting study. Open optical scopes to inspect highlight roll-off." : "Display P3 暖调建筑光影样张，可在检视舞台开启示波器观察高光滚降。"
            ),
            (
                "02_Nordic_Mist_Horizon_P3.jpg", 800, 520, .nordicMist,
                isEnglish ? ["Display P3", "Cool", "Nature"] : ["Display P3", "冷调", "自然"],
                5,
                isEnglish ? "Cool misty horizon study ideal for vectorscope and palette matching." : "冷调薄雾地平线，适合体验矢量示波器与配色检索。"
            ),
            (
                "03_Crimson_Lacquer_Study_P3.jpg", 640, 640, .crimsonLacquer,
                isEnglish ? ["Display P3", "Wide Gamut", "Still Life"] : ["Display P3", "广色域", "静物"],
                5,
                isEnglish ? "Wide-gamut crimson lacquer still life showcasing Display P3 red channel headroom." : "广色域朱红漆面静物，展示 Display P3 红色通道动态范围。"
            ),
            (
                "04_Emerald_Glass_Prism_P3.jpg", 640, 800, .emeraldPrism,
                isEnglish ? ["Glass", "Optics", "Emerald"] : ["玻璃材质", "光学", "翠绿"],
                4,
                isEnglish ? "Optical glass prism refraction and soft shadow falloff." : "光学玻璃棱镜折射与柔和阴影过渡。"
            ),
            (
                "05_Bauhaus_Grid_Poster.jpg", 600, 800, .bauhausGrid,
                isEnglish ? ["Layout", "Grid", "Reference"] : ["平面排版", "网格", "参考"],
                4,
                isEnglish ? "Swiss grid composition and classic primary color balance study." : "瑞士网格构图与经典三原色平衡研究。"
            ),
            (
                "06_Terracotta_Ceramic_Study.jpg", 720, 540, .terracottaCeramic,
                isEnglish ? ["Color Reference", "Terracotta", "Indigo"] : ["配色参考", "陶土", "靛蓝"],
                4,
                isEnglish ? "Warm terracotta and deep cobalt complementary color study." : "暖陶土与深钴蓝互补配色参考。"
            ),
            (
                "07_Twilight_Spectrum_P3.jpg", 840, 420, .twilightSpectrum,
                isEnglish ? ["Gradient", "Scopes", "Twilight"] : ["渐变", "示波器", "暮光"],
                4,
                isEnglish ? "Smooth twilight spectrum ideal for checking RGB Parade balance." : "平滑暮光色谱，适合在示波器中检视 RGB 分量分布。"
            ),
            (
                "08_Brutalist_Concrete_Mono.jpg", 640, 800, .brutalistMono,
                isEnglish ? ["Monochrome", "Architecture", "Exposure"] : ["黑白", "建筑", "曝光"],
                5,
                isEnglish ? "High-contrast monochrome architecture study for exposure zone analysis." : "高反差灰阶建筑光影，适合体验曝光分区检视。"
            ),
            (
                "09_Typography_Swiss_Specimen.jpg", 760, 540, .swissTypeSpecimen,
                isEnglish ? ["Typography", "Poster", "Swiss"] : ["字体排版", "海报", "瑞士风"],
                4,
                isEnglish ? "Live CoreText specimen rendered for crisp typographic zoom inspection." : "CoreText 现场排版生成，检验高清文字锐度。"
            ),
            (
                "10_Editorial_Serif_Specimen.jpg", 640, 760, .editorialSerif,
                isEnglish ? ["Typography", "Editorial", "Serif"] : ["字体排版", "杂志", "衬线"],
                3,
                isEnglish ? "Serif type scale and leading rhythm editorial specimen." : "衬线字阶与行距比例样张。"
            ),
            (
                "11_Grade_Before_Neutral.jpg", 800, 450, .gradeBefore,
                isEnglish ? ["Color Grade", "Neutral", "Film Frame"] : ["调色对比", "原片", "电影帧"],
                4,
                isEnglish ? "Neutral daylight frame. Select 11 and 12 and press C to compare side by side." : "中性自然光原片，选中 11 与 12 按 C 同台比稿。"
            ),
            (
                "12_Grade_After_Cinema.jpg", 800, 450, .gradeAfter,
                isEnglish ? ["Color Grade", "Cinema", "Teal & Orange"] : ["调色对比", "电影感", "青橙"],
                5,
                isEnglish ? "Cinematic teal-and-orange grade. Press C with 11 for split-curtain inspection." : "青橙电影感调色成品，按 C 可卷帘对照色彩差异。"
            ),
        ]

        var stillPaths: [String] = []
        stillPaths.reserveCapacity(stillSpecs.count)
        for spec in stillSpecs {
            let outURL = stagingDir.appendingPathComponent(spec.file)
            if writeDisplayP3Still(to: outURL, width: spec.w, height: spec.h, style: spec.style) {
                stillPaths.append(outURL.path)
            }
        }

        // 3. Synthesize 2 looping short videos (.mov, H.264, 480x270, 2.0s)
        let video1URL = stagingDir.appendingPathComponent("13_Kinetic_Light_Sweep.mov")
        let video2URL = stagingDir.appendingPathComponent("14_Chroma_Orbit_Loop.mov")
        let v1Ok = await writeLoopingVideo(to: video1URL, variant: .goldenSweep)
        let v2Ok = await writeLoopingVideo(to: video2URL, variant: .chromaOrbit)

        // 4. Synthesize 2 harmonic stereo audio files (.m4a AAC 48kHz, 3.0s)
        let audio1URL = stagingDir.appendingPathComponent("15_Ambient_Cmaj9_Pad.m4a")
        let audio2URL = stagingDir.appendingPathComponent("16_Minimal_Pulse_120BPM.m4a")
        let a1Ok = await writeHarmonicAudioM4A(to: audio1URL, variant: .ambientPad)
        let a2Ok = await writeHarmonicAudioM4A(to: audio2URL, variant: .pulse120BPM)

        // 5. Synthesize 2 valid binary glTF 2.0 3D meshes (.glb)
        let glb1URL = stagingDir.appendingPathComponent("17_Faceted_Prism_Sculpture.glb")
        let glb2URL = stagingDir.appendingPathComponent("18_Architectural_Torus_Study.glb")
        let g1Ok = writeProceduralGLB(to: glb1URL, shape: .octahedronCrystal)
        let g2Ok = writeProceduralGLB(to: glb2URL, shape: .torusRing)

        // 6. Import physical media in clean folder batches
        let stillIds = importBatch(lib: lib, paths: stillPaths, folderId: fStills)
        for (idx, itemId) in stillIds.enumerated() where idx < stillSpecs.count {
            let spec = stillSpecs[idx]
            _ = lib.updateItemsBatch(
                ids: [itemId],
                tagsAdd: spec.tags,
                annotation: spec.note,
                star: spec.star,
                journalDir: nil
            )
        }

        var motionPaths: [String] = []
        var motionMeta: [(tags: [String], star: Int, note: String)] = []
        if v1Ok {
            motionPaths.append(video1URL.path)
            motionMeta.append((
                isEnglish ? ["Motion", "Light Loop", "Scopes"] : ["动态视频", "循环光影", "示波器"],
                5,
                isEnglish ? "2-second looping light sweep. Hover to scrub frames live." : "2 秒循环动态光带，悬停卡片可实时划动预览帧。"
            ))
        }
        if v2Ok {
            motionPaths.append(video2URL.path)
            motionMeta.append((
                isEnglish ? ["Motion", "Chroma", "Loop"] : ["动态视频", "色环", "循环"],
                4,
                isEnglish ? "Display P3 looping chroma orbit motion sample." : "Display P3 循环色环动态样片。"
            ))
        }
        if a1Ok {
            motionPaths.append(audio1URL.path)
            motionMeta.append((
                isEnglish ? ["Audio", "Ambient", "Cmaj9"] : ["音频", "环境声", "Cmaj9"],
                4,
                isEnglish ? "48 kHz stereo harmonic pad. Hover to audition waveform." : "48 kHz 立体声和声垫音，悬停卡片即可试听波形。"
            ))
        }
        if a2Ok {
            motionPaths.append(audio2URL.path)
            motionMeta.append((
                isEnglish ? ["Audio", "120 BPM", "Pulse"] : ["音频", "120 BPM", "脉冲"],
                4,
                isEnglish ? "120 BPM minimal rhythmic pulse with key & loudness analysis." : "120 BPM 极简节拍脉冲，支持自动调性与响度分析。"
            ))
        }
        if g1Ok {
            motionPaths.append(glb1URL.path)
            motionMeta.append((
                isEnglish ? ["3D Model", "GLB", "Sculpture"] : ["3D 模型", "GLB", "雕塑"],
                5,
                isEnglish ? "Binary glTF 2.0 faceted crystal sculpture. Press Space to orbit 360°." : "纯二进制 glTF 2.0 晶体雕塑，按 Space 可 360° 轨道旋转。"
            ))
        }
        if g2Ok {
            motionPaths.append(glb2URL.path)
            motionMeta.append((
                isEnglish ? ["3D Model", "GLB", "Architecture"] : ["3D 模型", "GLB", "建筑"],
                4,
                isEnglish ? "Warm terracotta torus mesh for PBR lighting and roughness review." : "暖陶釉面圆环几何体，支持金属度与材质光影检视。"
            ))
        }

        let motionIds = importBatch(lib: lib, paths: motionPaths, folderId: fMotion3D)
        for (idx, itemId) in motionIds.enumerated() where idx < motionMeta.count {
            let m = motionMeta[idx]
            _ = lib.updateItemsBatch(
                ids: [itemId],
                tagsAdd: m.tags,
                annotation: m.note,
                star: m.star,
                journalDir: nil
            )
        }

        // 7. Create 6 inline virtual assets (2 palettes, 2 prompts, 1 easing curve, 1 quick tour note)
        let designFolders = fDesign.map { [$0] } ?? []
        var virtualIds: [String] = []

        let vSpecs: [(kind: VirtualPayloadKind, name: String, body: String, json: [String: Any]?, tags: [String], star: Int)] = [
            (
                .palette,
                isEnglish ? "Kyoto Autumn Earth" : "京都秋陶色板",
                "#C85A32, #E3A857, #2B3A4A, #7A8B7B, #F2EAE1",
                ["colors": ["#C85A32", "#E3A857", "#2B3A4A", "#7A8B7B", "#F2EAE1"]],
                isEnglish ? ["Palette", "Warm", "Brand"] : ["色板", "暖调", "品牌配色"],
                5
            ),
            (
                .palette,
                isEnglish ? "Pacific Twilight Glass" : "暮海琉璃色板",
                "#0F203C, #2E6F95, #72B5C7, #E88D67, #F7F3EC",
                ["colors": ["#0F203C", "#2E6F95", "#72B5C7", "#E88D67", "#F7F3EC"]],
                isEnglish ? ["Palette", "Cool", "Glass"] : ["色板", "冷调", "玻璃感"],
                4
            ),
            (
                .promptTemplate,
                isEnglish ? "Architectural Light Direction" : "建筑自然光 Prompt",
                "Minimalist concrete gallery bathed in late-afternoon golden raking light, subtle floor caustics, 50mm medium-format lens, Display P3 color depth, calm editorial framing, zero clutter.",
                nil,
                isEnglish ? ["Prompt", "Lighting", "Architecture"] : ["Prompt", "光影", "建筑"],
                4
            ),
            (
                .promptTemplate,
                isEnglish ? "Studio Product Key & Flag" : "棚拍静物布光配方",
                "Sculpted ceramic vessel on matte basalt surface, large overhead diffused softbox gradient, negative-fill black flag on camera left for crisp shadow edge, warm tungsten rim highlight.",
                nil,
                isEnglish ? ["Prompt", "Still Life", "Lighting"] : ["Prompt", "静物", "布光"],
                4
            ),
            (
                .easingCurve,
                isEnglish ? "Critically Damped Reveal" : "临界阻尼过渡曲线",
                "cubic-bezier(0.22, 1.00, 0.36, 1.00)",
                ["points": [0.22, 1.00, 0.36, 1.00]],
                isEnglish ? ["Motion", "Easing", "Interaction"] : ["动效", "缓动曲线", "交互"],
                4
            ),
            (
                .markdownNote,
                isEnglish ? "Three-Minute Studio Tour" : "三分钟上手清单",
                isEnglish
                    ? """
                    # Welcome to Trove Studio Demo

                    Try five calm gestures right here:
                    - Scroll or pinch to zoom across 120 Hz masonry
                    - Press **Space** on any image, video, audio, or 3D card to inspect
                    - Select two frames and press **C** to compare side by side
                    - Open optical scopes inside a photo or video stage
                    - Hold **Option (⌥)** on the wall to reveal X-Ray links and version badges
                    """
                    : """
                    # 欢迎体验 Trove 演示库

                    不用导入个人文件，现在就能试这五个手势：
                    - 滚轮或双指缩放，感受 120 Hz 混排墙面
                    - 选中图片、视频、音频或 3D 卡片，按 **空格** 展开检视舞台
                    - 选中「11 原片」与「12 电影感」，按 **C** 进入同台比稿
                    - 在图片或视频舞台里开启实时光学示波器
                    - 在主墙按住 **Option (⌥)**，透视素材间的图集连线与谱系
                    """,
                nil,
                isEnglish ? ["Guide", "Note"] : ["指南", "笔记"],
                5
            ),
        ]

        for v in vSpecs {
            let res = lib.createVirtualAsset(
                kind: v.kind,
                name: v.name,
                bodyText: v.body,
                bodyJson: v.json,
                tags: v.tags,
                folders: designFolders,
                journalDir: nil
            )
            if let vid = extractCreatedId(res) {
                virtualIds.append(vid)
                _ = lib.updateItemsBatch(ids: [vid], star: v.star, journalDir: nil)
            }
        }

        let allIds = stillIds + motionIds + virtualIds
        guard !allIds.isEmpty else {
            throw GeneratorError.failedToImportAssets
        }

        // 8. Mark 5 curated highlights as triage picks
        let pickIds = Array(stillIds.prefix(3)) + Array(motionIds.prefix(1)) + Array(virtualIds.prefix(1))
        if !pickIds.isEmpty {
            _ = lib.workflowMutate(
                op: "triage.set",
                payload: [
                    "itemIds": pickIds,
                    "triage": TriageFlag.pick.rawValue,
                ]
            )
        }

        // 9. Create a curated Spatial Moodboard with Schema v4 persisted edges (bounds-safe against partial import)
        if !stillIds.isEmpty {
            func safeStillId(_ preferredIndex: Int) -> String {
                if stillIds.indices.contains(preferredIndex) {
                    return stillIds[preferredIndex]
                }
                return stillIds[preferredIndex % stillIds.count]
            }
            let boardId = "mb_demo_editorial"
            let nodeSpecs: [(id: String, itemId: String, x: Double, y: Double, w: Double, h: Double, title: String)] = [
                ("n_demo_1", safeStillId(0), 96, 120, 240, 300, isEnglish ? "Key Light Reference" : "主光方向"),
                ("n_demo_2", safeStillId(1), 400, 108, 290, 190, isEnglish ? "Atmosphere Balance" : "冷调氛围"),
                ("n_demo_3", safeStillId(2), 420, 340, 220, 220, isEnglish ? "P3 Accent Anchor" : "高饱和点缀"),
                ("n_demo_4", safeStillId(10), 750, 140, 260, 150, isEnglish ? "Neutral Frame" : "中性原片"),
                ("n_demo_5", safeStillId(11), 750, 340, 260, 150, isEnglish ? "Cinema Grade" : "电影调色"),
            ]
            let nodes: [[String: Any]] = nodeSpecs.enumerated().map { idx, n in
                [
                    "id": n.id,
                    "itemId": n.itemId,
                    "x": n.x,
                    "y": n.y,
                    "w": n.w,
                    "h": n.h,
                    "zIndex": idx,
                    "note": n.title,
                    "kind": "image",
                    "rotation": 0.0,
                    "locked": false,
                    "aspectLocked": true,
                    "colorHex": "",
                    "title": n.title,
                ]
            }
            let boardPayload: [String: Any] = [
                "board": [
                    "id": boardId,
                    "name": isEnglish ? "Editorial Light & Color Study" : "光影与色彩企划板",
                    "items": nodes,
                    "updatedAt": Date().timeIntervalSince1970,
                ]
            ]
            _ = lib.workflowMutate(op: "moodboard.upsert", payload: boardPayload)

            let edges: [MoodboardEdgeRecord] = [
                MoodboardEdgeRecord(
                    id: "edge_demo_1",
                    boardId: boardId,
                    fromNodeId: "n_demo_1",
                    toNodeId: "n_demo_2",
                    relationKind: "contrast",
                    label: isEnglish ? "Warm / Cool" : "冷暖对照",
                    colorHex: "#E3A857",
                    syncAssetLink: true,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                ),
                MoodboardEdgeRecord(
                    id: "edge_demo_2",
                    boardId: boardId,
                    fromNodeId: "n_demo_1",
                    toNodeId: "n_demo_3",
                    relationKind: "palette",
                    label: isEnglish ? "P3 Accent" : "色域锚点",
                    colorHex: "#E05246",
                    syncAssetLink: true,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                ),
                MoodboardEdgeRecord(
                    id: "edge_demo_3",
                    boardId: boardId,
                    fromNodeId: "n_demo_4",
                    toNodeId: "n_demo_5",
                    relationKind: "derived",
                    label: isEnglish ? "LUT Grade" : "调色衍生",
                    colorHex: "#38BDF8",
                    syncAssetLink: true,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
                ),
            ]
            for edge in edges {
                _ = lib.upsertMoodboardEdge(edge)
            }
        }

        // 10. Create 1 Branchable 3-Step Visual Trail (Schema v4, bounds-safe)
        if let firstStill = stillIds.first,
           let trail = lib.createVisualTrail(
               id: "tr_demo_lookdev",
               name: isEnglish ? "Look-Dev Exploration" : "视觉风格探索轨迹",
               description: isEnglish
                   ? "From architectural raking light to palette harmony and kinetic test."
                   : "从建筑侧光出发，推演配色比例并落到动态循环验证。"
           )
        {
            let step1 = lib.addTrailStep(
                trailId: trail.id,
                parentStepId: nil,
                assetId: firstStill,
                note: isEnglish ? "1. Anchor warm raking light direction" : "1. 锚定黄金时段建筑侧光",
                sortOrder: 0
            )
            let step2Asset = virtualIds.first ?? (stillIds.indices.contains(2) ? stillIds[2] : firstStill)
            let step2 = lib.addTrailStep(
                trailId: trail.id,
                parentStepId: step1?.id,
                assetId: step2Asset,
                note: isEnglish ? "2. Extract earth & indigo color balance" : "2. 提炼陶土与钴蓝配色比例",
                sortOrder: 1
            )
            let step3Asset = motionIds.first ?? stillIds.last ?? firstStill
            _ = lib.addTrailStep(
                trailId: trail.id,
                parentStepId: step2?.id,
                assetId: step3Asset,
                note: isEnglish ? "3. Validate motion rhythm & highlights" : "3. 验证动态光影节奏与高光过渡",
                sortOrder: 2
            )
        }

        lib.checkpoint(truncate: true)

        let totalBytes = directorySizeBytes(at: targetURL)
        return GenerationResult(
            libraryURL: targetURL,
            itemCount: allIds.count,
            totalBytes: totalBytes,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - start,
            reusedExisting: false
        )
    }

    // MARK: - FFI Import & Extraction Helpers

    private static func importBatch(
        lib: TroveLibraryHandle,
        paths: [String],
        folderId: String?
    ) -> [String] {
        guard !paths.isEmpty else { return [] }
        var params: [String: Any] = ["paths": paths]
        if let folderId, !folderId.isEmpty {
            params["folder_id"] = folderId
        }
        guard let res = lib.runAction(name: "import.files", params: params, dryRun: false, journalDir: nil),
              FFIJSON.isSuccess(res)
        else { return [] }
        let d = FFIJSON.unwrapData(res)
        if let ids = d["ids"] as? [String], !ids.isEmpty {
            return ids
        }
        if let result = d["result"] as? [String: Any],
           let ids = result["ids"] as? [String], !ids.isEmpty
        {
            return ids
        }
        if let items = d["items"] as? [[String: Any]] {
            return items.compactMap { $0["id"] as? String }
        }
        if let imported = d["imported"] as? [[String: Any]] {
            return imported.compactMap { $0["id"] as? String }
        }
        if let single = d["id"] as? String, !single.isEmpty {
            return [single]
        }
        return []
    }

    private static func extractCreatedId(_ res: [String: Any]?) -> String? {
        guard let res, FFIJSON.isSuccess(res) else { return nil }
        let d = FFIJSON.unwrapData(res)
        for key in ["id", "fid", "item_id", "itemId"] {
            if let v = d[key] as? String, !v.isEmpty {
                return v
            }
        }
        for nestedKey in ["folder", "item", "result"] {
            if let nested = d[nestedKey] as? [String: Any] {
                for key in ["id", "fid", "item_id", "itemId"] {
                    if let v = nested[key] as? String, !v.isEmpty {
                        return v
                    }
                }
            }
        }
        return nil
    }

    private static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in en {
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true
            {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Display P3 Still Image Synthesizer (CoreGraphics + CoreText)

    private enum StillStyle {
        case goldenMonolith
        case nordicMist
        case crimsonLacquer
        case emeraldPrism
        case bauhausGrid
        case terracottaCeramic
        case twilightSpectrum
        case brutalistMono
        case swissTypeSpecimen
        case editorialSerif
        case gradeBefore
        case gradeAfter
    }

    private static func p3Color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(colorSpace: cs, components: [r, g, b, a]) ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func writeDisplayP3Still(to url: URL, width: Int, height: Int, style: StillStyle) -> Bool {
        guard let cs = CGColorSpace(name: CGColorSpace.displayP3),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return false }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)

        func fillGradient(_ colors: [CGColor], start: CGPoint, end: CGPoint) {
            guard let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: nil) else { return }
            ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        func fillRadial(_ colors: [CGColor], center: CGPoint, radius: CGFloat) {
            guard let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: nil) else { return }
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
        }

        switch style {
        case .goldenMonolith:
            fillGradient([p3Color(0.10, 0.09, 0.11), p3Color(0.26, 0.19, 0.14), p3Color(0.84, 0.56, 0.30)],
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h))
            // Diagonal sunlight shaft
            ctx.saveGState()
            let shaft = CGMutablePath()
            shaft.move(to: CGPoint(x: w * 0.18, y: h))
            shaft.addLine(to: CGPoint(x: w * 0.92, y: h))
            shaft.addLine(to: CGPoint(x: w * 0.65, y: 0))
            shaft.addLine(to: CGPoint(x: w * 0.04, y: 0))
            shaft.closeSubpath()
            ctx.addPath(shaft)
            ctx.clip()
            fillGradient([p3Color(1.0, 0.88, 0.62, 0.42), p3Color(0.95, 0.52, 0.24, 0.05)],
                         start: CGPoint(x: w * 0.75, y: h), end: CGPoint(x: w * 0.2, y: 0))
            ctx.restoreGState()
            // Architectural monolith
            ctx.setFillColor(p3Color(0.14, 0.13, 0.15))
            ctx.fill(CGRect(x: w * 0.34, y: h * 0.14, width: w * 0.32, height: h * 0.66))
            ctx.setFillColor(p3Color(0.98, 0.78, 0.48, 0.88))
            ctx.fill(CGRect(x: w * 0.62, y: h * 0.14, width: w * 0.04, height: h * 0.66))

        case .nordicMist:
            fillGradient([p3Color(0.08, 0.14, 0.22), p3Color(0.24, 0.40, 0.54), p3Color(0.76, 0.86, 0.92)],
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h))
            fillRadial([p3Color(0.94, 0.97, 1.0, 0.75), p3Color(0.55, 0.74, 0.86, 0.0)],
                       center: CGPoint(x: w * 0.66, y: h * 0.68), radius: w * 0.36)
            // Layered mountain silhouettes
            for (idx, amp) in [(0, 0.46), (1, 0.34), (2, 0.22)] {
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: 0))
                let steps = 16
                for s in 0...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let ridge = h * CGFloat(amp) + sin(t * .pi * CGFloat(2 + idx) + CGFloat(idx)) * h * 0.06
                    path.addLine(to: CGPoint(x: t * w, y: ridge))
                }
                path.addLine(to: CGPoint(x: w, y: 0))
                path.closeSubpath()
                let shade = CGFloat(0.28 - Double(idx) * 0.08)
                ctx.setFillColor(p3Color(shade * 0.7, shade * 0.95, shade * 1.25, 0.92))
                ctx.addPath(path)
                ctx.fillPath()
            }

        case .crimsonLacquer:
            fillGradient([p3Color(0.11, 0.04, 0.05), p3Color(0.28, 0.06, 0.08)],
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h))
            // Soft cast shadow
            fillRadial([p3Color(0.03, 0.01, 0.01, 0.72), p3Color(0.03, 0.01, 0.01, 0.0)],
                       center: CGPoint(x: w * 0.56, y: h * 0.28), radius: w * 0.34)
            // Display P3 vermilion sphere
            let r = w * 0.28
            let sphereRect = CGRect(x: w * 0.5 - r, y: h * 0.54 - r, width: r * 2, height: r * 2)
            ctx.saveGState()
            ctx.addEllipse(in: sphereRect)
            ctx.clip()
            fillRadial([p3Color(1.0, 0.24, 0.16), p3Color(0.86, 0.06, 0.09), p3Color(0.32, 0.02, 0.04)],
                       center: CGPoint(x: w * 0.42, y: h * 0.64), radius: r * 1.45)
            // Specular catchlight
            ctx.setFillColor(p3Color(1.0, 0.92, 0.88, 0.70))
            ctx.fillEllipse(in: CGRect(x: w * 0.38, y: h * 0.65, width: r * 0.24, height: r * 0.14))
            ctx.restoreGState()

        case .emeraldPrism:
            fillGradient([p3Color(0.04, 0.12, 0.10), p3Color(0.08, 0.24, 0.19), p3Color(0.16, 0.34, 0.26)],
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h))
            fillRadial([p3Color(0.16, 0.92, 0.64, 0.50), p3Color(0.04, 0.24, 0.18, 0.0)],
                       center: CGPoint(x: w * 0.52, y: h * 0.54), radius: w * 0.44)
            // Translucent layered glass planes
            for i in 0..<4 {
                let offset = CGFloat(i) * 28.0
                let rect = CGRect(x: w * 0.18 + offset, y: h * 0.18 + offset * 0.8, width: w * 0.48, height: h * 0.52)
                let path = CGPath(roundedRect: rect, cornerWidth: 18, cornerHeight: 18, transform: nil)
                ctx.setFillColor(p3Color(0.24, 0.88, 0.66, 0.18 + CGFloat(i) * 0.05))
                ctx.addPath(path)
                ctx.fillPath()
                ctx.setStrokeColor(p3Color(0.72, 1.0, 0.88, 0.45))
                ctx.setLineWidth(1.5)
                ctx.addPath(path)
                ctx.strokePath()
            }

        case .bauhausGrid:
            ctx.setFillColor(p3Color(0.95, 0.93, 0.89))
            ctx.fill(bounds)
            ctx.setFillColor(p3Color(0.86, 0.22, 0.16))
            ctx.fillEllipse(in: CGRect(x: w * 0.12, y: h * 0.46, width: w * 0.46, height: w * 0.46))
            ctx.setFillColor(p3Color(0.12, 0.30, 0.68))
            ctx.fill(CGRect(x: w * 0.44, y: h * 0.16, width: w * 0.44, height: h * 0.36))
            ctx.setFillColor(p3Color(0.94, 0.72, 0.14))
            ctx.fill(CGRect(x: w * 0.12, y: h * 0.16, width: w * 0.26, height: h * 0.24))
            ctx.setFillColor(p3Color(0.10, 0.10, 0.11))
            ctx.fill(CGRect(x: w * 0.12, y: h * 0.42, width: w * 0.76, height: 6))
            ctx.fill(CGRect(x: w * 0.40, y: h * 0.16, width: 6, height: h * 0.68))

        case .terracottaCeramic:
            fillGradient([p3Color(0.94, 0.89, 0.84), p3Color(0.86, 0.76, 0.68)],
                         start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0))
            // Cobalt backdrop band
            ctx.setFillColor(p3Color(0.14, 0.24, 0.42))
            ctx.fill(CGRect(x: 0, y: h * 0.42, width: w, height: h * 0.58))
            // Ceramic vessel silhouette
            ctx.setFillColor(p3Color(0.80, 0.37, 0.22))
            ctx.fillEllipse(in: CGRect(x: w * 0.30, y: h * 0.16, width: w * 0.40, height: h * 0.56))
            ctx.setFillColor(p3Color(0.92, 0.66, 0.34, 0.65))
            ctx.fillEllipse(in: CGRect(x: w * 0.36, y: h * 0.32, width: w * 0.14, height: h * 0.28))

        case .twilightSpectrum:
            fillGradient([
                p3Color(0.06, 0.10, 0.24),
                p3Color(0.18, 0.38, 0.68),
                p3Color(0.58, 0.32, 0.64),
                p3Color(0.95, 0.46, 0.32),
                p3Color(0.99, 0.82, 0.46),
            ], start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h))
            // Subtle calibration horizon bars
            ctx.setFillColor(p3Color(1, 1, 1, 0.18))
            ctx.fill(CGRect(x: 0, y: h * 0.49, width: w, height: 2))

        case .brutalistMono:
            fillGradient([p3Color(0.06, 0.06, 0.07), p3Color(0.92, 0.92, 0.94)],
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h))
            // 10-step luminance architectural louvers (ideal for EL Zone exposure scope)
            let steps = 10
            let bandW = w * 0.72 / CGFloat(steps)
            for i in 0..<steps {
                let lum = CGFloat(i) / CGFloat(steps - 1)
                ctx.setFillColor(p3Color(lum, lum, lum))
                ctx.fill(CGRect(
                    x: w * 0.14 + CGFloat(i) * bandW,
                    y: h * 0.14,
                    width: bandW - 3,
                    height: h * 0.72
                ))
            }

        case .swissTypeSpecimen:
            ctx.setFillColor(p3Color(0.97, 0.96, 0.94))
            ctx.fill(bounds)
            ctx.setFillColor(p3Color(0.88, 0.24, 0.18))
            ctx.fill(CGRect(x: 44, y: h - 76, width: 64, height: 8))
            drawCoreText(ctx: ctx, text: "Optical Rhythm", fontName: "HelveticaNeue-Bold", size: 58, color: p3Color(0.08, 0.08, 0.09), point: CGPoint(x: 44, y: h - 165))
            drawCoreText(ctx: ctx, text: "120 Hz · Display P3 · Native Metal", fontName: "HelveticaNeue-Medium", size: 22, color: p3Color(0.36, 0.36, 0.40), point: CGPoint(x: 46, y: h - 210))
            ctx.setStrokeColor(p3Color(0.12, 0.12, 0.14, 0.20))
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: 44, y: 44, width: w - 88, height: 210))
            drawCoreText(ctx: ctx, text: "Aa Bb Cc 0123456789", fontName: "HelveticaNeue-Light", size: 42, color: p3Color(0.12, 0.12, 0.14), point: CGPoint(x: 64, y: 150))
            drawCoreText(ctx: ctx, text: "Concentric geometry & restrained typographic scale.", fontName: "HelveticaNeue", size: 17, color: p3Color(0.42, 0.42, 0.46), point: CGPoint(x: 64, y: 92))

        case .editorialSerif:
            ctx.setFillColor(p3Color(0.11, 0.10, 0.10))
            ctx.fill(bounds)
            drawCoreText(ctx: ctx, text: "ISSUE 01", fontName: "HelveticaNeue-Medium", size: 14, color: p3Color(0.86, 0.72, 0.48), point: CGPoint(x: 48, y: h - 74))
            drawCoreText(ctx: ctx, text: "Form &", fontName: "Georgia-Bold", size: 74, color: p3Color(0.96, 0.94, 0.90), point: CGPoint(x: 48, y: h - 190))
            drawCoreText(ctx: ctx, text: "Stillness", fontName: "Georgia-Italic", size: 74, color: p3Color(0.86, 0.72, 0.48), point: CGPoint(x: 48, y: h - 275))
            ctx.setFillColor(p3Color(0.86, 0.72, 0.48, 0.35))
            ctx.fill(CGRect(x: 48, y: h - 312, width: w - 96, height: 1.5))
            drawCoreText(ctx: ctx, text: "Craft shows in quiet surfaces and honest spacing.", fontName: "Georgia", size: 19, color: p3Color(0.76, 0.74, 0.70), point: CGPoint(x: 48, y: h - 365))

        case .gradeBefore, .gradeAfter:
            let isCinema = (style == .gradeAfter)
            let skyTop = isCinema ? p3Color(0.05, 0.18, 0.24) : p3Color(0.46, 0.56, 0.64)
            let skyBot = isCinema ? p3Color(0.92, 0.52, 0.22) : p3Color(0.74, 0.76, 0.78)
            fillGradient([skyBot, skyTop], start: CGPoint(x: 0, y: h * 0.35), end: CGPoint(x: 0, y: h))
            // Foreground road / studio plane
            ctx.setFillColor(isCinema ? p3Color(0.06, 0.11, 0.14) : p3Color(0.32, 0.34, 0.35))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.38))
            // Subject silhouette & key rim
            let keyColor = isCinema ? p3Color(1.0, 0.68, 0.30) : p3Color(0.88, 0.86, 0.84)
            fillRadial([keyColor, p3Color(0, 0, 0, 0)], center: CGPoint(x: w * 0.68, y: h * 0.52), radius: w * 0.28)
            ctx.setFillColor(isCinema ? p3Color(0.08, 0.14, 0.18) : p3Color(0.24, 0.25, 0.26))
            ctx.fill(CGRect(x: w * 0.26, y: h * 0.18, width: w * 0.16, height: h * 0.48))
            ctx.setFillColor(isCinema ? p3Color(0.12, 0.20, 0.24) : p3Color(0.36, 0.37, 0.38))
            ctx.fill(CGRect(x: w * 0.46, y: h * 0.18, width: w * 0.12, height: h * 0.34))
            drawCoreText(
                ctx: ctx,
                text: isCinema ? "GRADE · CINEMA P3" : "LOG · NEUTRAL",
                fontName: "HelveticaNeue-Medium",
                size: 13,
                color: p3Color(1, 1, 1, 0.75),
                point: CGPoint(x: 24, y: 24)
            )
        }

        guard let cgImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private static func drawCoreText(
        ctx: CGContext,
        text: String,
        fontName: String,
        size: CGFloat,
        color: CGColor,
        point: CGPoint
    ) {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = point
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - Looping H.264 Video Synthesizer (AVAssetWriter)

    private enum VideoVariant {
        case goldenSweep
        case chromaOrbit
    }

    private static func writeLoopingVideo(to url: URL, variant: VideoVariant) async -> Bool {
        let width = 480
        let height = 270
        let fps: Int32 = 24
        let totalFrames = 48 // 2.0 seconds seamless loop

        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 420_000,
                AVVideoMaxKeyFrameIntervalKey: 24,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else { break }
            var pbOut: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
                  let pb = pbOut
            else { continue }

            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb),
               let ctx = CGContext(
                   data: base,
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                   space: cs,
                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
               )
            {
                let t = CGFloat(frameIdx) / CGFloat(totalFrames)
                let phase = t * .pi * 2.0
                let w = CGFloat(width)
                let h = CGFloat(height)

                switch variant {
                case .goldenSweep:
                    ctx.setFillColor(p3Color(0.07, 0.08, 0.11))
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    let cx = w * (0.5 + 0.36 * sin(phase))
                    let barRect = CGRect(x: cx - 54, y: 0, width: 108, height: h)
                    if let grad = CGGradient(
                        colorsSpace: cs,
                        colors: [p3Color(0.95, 0.54, 0.18, 0.0), p3Color(1.0, 0.80, 0.42, 0.92), p3Color(0.95, 0.54, 0.18, 0.0)] as CFArray,
                        locations: [0.0, 0.5, 1.0]
                    ) {
                        ctx.drawLinearGradient(grad, start: CGPoint(x: barRect.minX, y: 0), end: CGPoint(x: barRect.maxX, y: 0), options: [])
                    }
                    ctx.setStrokeColor(p3Color(1, 1, 1, 0.20))
                    ctx.setLineWidth(1.5)
                    ctx.stroke(CGRect(x: 36, y: 36, width: w - 72, height: h - 72))

                case .chromaOrbit:
                    ctx.setFillColor(p3Color(0.06, 0.09, 0.16))
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    for orb in 0..<3 {
                        let a = phase + CGFloat(orb) * (.pi * 2.0 / 3.0)
                        let ox = w * 0.5 + cos(a) * 86.0
                        let oy = h * 0.5 + sin(a) * 48.0
                        let col: CGColor = orb == 0
                            ? p3Color(0.98, 0.36, 0.28, 0.80)
                            : (orb == 1 ? p3Color(0.24, 0.78, 0.88, 0.80) : p3Color(0.95, 0.78, 0.32, 0.80))
                        if let grad = CGGradient(colorsSpace: cs, colors: [col, p3Color(0, 0, 0, 0)] as CFArray, locations: [0, 1]) {
                            ctx.drawRadialGradient(grad, startCenter: CGPoint(x: ox, y: oy), startRadius: 0, endCenter: CGPoint(x: ox, y: oy), endRadius: 72, options: [])
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            _ = adaptor.append(pb, withPresentationTime: pts)
        }

        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        return writer.status == .completed
    }

    // MARK: - Real Harmonic Stereo Audio Synthesizer (AAC 48 kHz .m4a via AVAssetWriter)

    private enum AudioVariant {
        case ambientPad
        case pulse120BPM
    }

    private static func writeHarmonicAudioM4A(to url: URL, variant: AudioVariant) async -> Bool {
        let sampleRate: Double = 48_000
        let channels = 2
        let durationSec: Double = 3.0
        let totalFrames = Int(sampleRate * durationSec)
        let chunkFrames = 4096

        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return false }
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let fmt = formatDesc else {
            return false
        }

        let freqsL: [Double]
        let freqsR: [Double]
        switch variant {
        case .ambientPad:
            // Cmaj9 lush chord (C4, E4, G4, B4, D5)
            freqsL = [261.63, 329.63, 392.00, 493.88, 587.33]
            freqsR = [262.10, 329.10, 392.60, 493.20, 588.00]
        case .pulse120BPM:
            // Am7 chord (A3, C4, E4, G4)
            freqsL = [220.00, 261.63, 329.63, 392.00]
            freqsR = [220.30, 261.30, 330.00, 391.60]
        }

        var frameOffset = 0
        while frameOffset < totalFrames {
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let count = min(chunkFrames, totalFrames - frameOffset)
            let byteCount = count * channels * MemoryLayout<Float>.size
            var samples = [Float](repeating: 0, count: count * channels)

            for i in 0..<count {
                let gIdx = frameOffset + i
                let t = Double(gIdx) / sampleRate
                let fadeIn = min(1.0, t / 0.12)
                let fadeOut = min(1.0, max(0.0, (durationSec - t) / 0.35))
                let env: Double
                switch variant {
                case .ambientPad:
                    env = fadeIn * fadeOut * (0.85 + 0.15 * sin(2.0 * .pi * 0.65 * t))
                case .pulse120BPM:
                    let beatPos = (t * 2.0).truncatingRemainder(dividingBy: 1.0) // 120 BPM = 2 beats/sec
                    let pluck = exp(-beatPos * 6.5)
                    env = fadeIn * fadeOut * (0.20 + 0.80 * pluck)
                }

                var lSum = 0.0
                var rSum = 0.0
                for k in 0..<freqsL.count {
                    let w = 1.0 / Double(freqsL.count)
                    lSum += sin(2.0 * .pi * freqsL[k] * t) * w
                    rSum += sin(2.0 * .pi * freqsR[k] * t) * w
                }
                samples[i * 2] = Float(lSum * env * 0.42)
                samples[i * 2 + 1] = Float(rSum * env * 0.42)
            }

            var blockBuf: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuf
            ) == kCMBlockBufferNoErr, let bb = blockBuf else { break }

            let copyStatus = samples.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard copyStatus == kCMBlockBufferNoErr else { break }

            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: Int32(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(frameOffset), timescale: Int32(sampleRate)),
                decodeTimeStamp: .invalid
            )
            var sampleBuf: CMSampleBuffer?
            guard CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: bb,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: fmt,
                sampleCount: count,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuf
            ) == noErr, let sb = sampleBuf else { break }

            _ = input.append(sb)
            frameOffset += count
        }

        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        return writer.status == .completed
    }

    // MARK: - Lightweight Binary glTF 2.0 (.glb) Synthesizer

    private enum ProceduralGLBShape {
        case octahedronCrystal
        case torusRing
    }

    private static func writeProceduralGLB(to url: URL, shape: ProceduralGLBShape) -> Bool {
        var positions: [Float] = []
        var normals: [Float] = []
        var indices: [UInt16] = []
        let baseColor: [Double]
        let metallic: Double
        let roughness: Double

        switch shape {
        case .octahedronCrystal:
            baseColor = [0.76, 0.84, 0.92, 1.0]
            metallic = 0.78
            roughness = 0.24
            let verts: [(Float, Float, Float)] = [
                (0, 1.15, 0),
                (0.85, 0, 0),
                (0, 0, 0.85),
                (-0.85, 0, 0),
                (0, 0, -0.85),
                (0, -1.15, 0),
            ]
            let faces: [(Int, Int, Int)] = [
                (0, 2, 1), (0, 3, 2), (0, 4, 3), (0, 1, 4),
                (5, 1, 2), (5, 2, 3), (5, 3, 4), (5, 4, 1),
            ]
            for (fIdx, f) in faces.enumerated() {
                let a = verts[f.0], b = verts[f.1], c = verts[f.2]
                let ux = b.0 - a.0, uy = b.1 - a.1, uz = b.2 - a.2
                let vx = c.0 - a.0, vy = c.1 - a.1, vz = c.2 - a.2
                var nx = uy * vz - uz * vy
                var ny = uz * vx - ux * vz
                var nz = ux * vy - uy * vx
                let len = max(1e-5, sqrt(nx * nx + ny * ny + nz * nz))
                nx /= len; ny /= len; nz /= len
                for v in [a, b, c] {
                    positions.append(contentsOf: [v.0, v.1, v.2])
                    normals.append(contentsOf: [nx, ny, nz])
                }
                let base = UInt16(fIdx * 3)
                indices.append(contentsOf: [base, base + 1, base + 2])
            }

        case .torusRing:
            baseColor = [0.82, 0.42, 0.26, 1.0]
            metallic = 0.15
            roughness = 0.42
            let majorSeg = 20
            let minorSeg = 12
            let majorR: Float = 0.72
            let minorR: Float = 0.26
            for i in 0..<majorSeg {
                let u = Float(i) / Float(majorSeg) * .pi * 2.0
                let cu = cos(u), su = sin(u)
                for j in 0..<minorSeg {
                    let v = Float(j) / Float(minorSeg) * .pi * 2.0
                    let cv = cos(v), sv = sin(v)
                    let x = (majorR + minorR * cv) * cu
                    let y = minorR * sv
                    let z = (majorR + minorR * cv) * su
                    positions.append(contentsOf: [x, y, z])
                    normals.append(contentsOf: [cv * cu, sv, cv * su])
                }
            }
            for i in 0..<majorSeg {
                let nextI = (i + 1) % majorSeg
                for j in 0..<minorSeg {
                    let nextJ = (j + 1) % minorSeg
                    let a = UInt16(i * minorSeg + j)
                    let b = UInt16(nextI * minorSeg + j)
                    let c = UInt16(nextI * minorSeg + nextJ)
                    let d = UInt16(i * minorSeg + nextJ)
                    indices.append(contentsOf: [a, b, c, a, c, d])
                }
            }
        }

        let vertCount = positions.count / 3
        guard vertCount > 0, !indices.isEmpty else { return false }

        var minPos: [Float] = [Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude]
        var maxPos: [Float] = [-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude]
        for i in 0..<vertCount {
            for k in 0..<3 {
                let v = positions[i * 3 + k]
                if v < minPos[k] { minPos[k] = v }
                if v > maxPos[k] { maxPos[k] = v }
            }
        }

        var bin = Data()
        let posOffset = 0
        positions.withUnsafeBytes { bin.append(contentsOf: $0) }
        let posByteLength = bin.count

        let normOffset = bin.count
        normals.withUnsafeBytes { bin.append(contentsOf: $0) }
        let normByteLength = bin.count - normOffset

        let idxOffset = bin.count
        indices.withUnsafeBytes { bin.append(contentsOf: $0) }
        let idxByteLength = bin.count - idxOffset
        while bin.count % 4 != 0 { bin.append(0) }

        let gltf: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Trove DemoLibraryGenerator"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": shape == .octahedronCrystal ? "PrismSculpture" : "CeramicTorus"]],
            "materials": [[
                "name": "DemoPBR",
                "pbrMetallicRoughness": [
                    "baseColorFactor": baseColor,
                    "metallicFactor": metallic,
                    "roughnessFactor": roughness,
                ],
                "doubleSided": true,
            ]],
            "meshes": [[
                "primitives": [[
                    "attributes": ["POSITION": 0, "NORMAL": 1],
                    "indices": 2,
                    "material": 0,
                ]]
            ]],
            "buffers": [["byteLength": bin.count]],
            "bufferViews": [
                ["buffer": 0, "byteOffset": posOffset, "byteLength": posByteLength, "target": 34962],
                ["buffer": 0, "byteOffset": normOffset, "byteLength": normByteLength, "target": 34962],
                ["buffer": 0, "byteOffset": idxOffset, "byteLength": idxByteLength, "target": 34963],
            ],
            "accessors": [
                [
                    "bufferView": 0,
                    "componentType": 5126,
                    "count": vertCount,
                    "type": "VEC3",
                    "min": minPos.map { Double($0) },
                    "max": maxPos.map { Double($0) },
                ],
                [
                    "bufferView": 1,
                    "componentType": 5126,
                    "count": vertCount,
                    "type": "VEC3",
                ],
                [
                    "bufferView": 2,
                    "componentType": 5123,
                    "count": indices.count,
                    "type": "SCALAR",
                ],
            ],
        ]

        guard var jsonData = try? JSONSerialization.data(withJSONObject: gltf, options: [.sortedKeys]) else {
            return false
        }
        while jsonData.count % 4 != 0 { jsonData.append(0x20) } // space pad per glTF 2.0 spec

        let totalLength = UInt32(12 + 8 + jsonData.count + 8 + bin.count)
        var glb = Data(capacity: Int(totalLength))
        func appendLE(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
        }
        appendLE(0x46546C67) // "glTF"
        appendLE(2)          // version 2
        appendLE(totalLength)
        appendLE(UInt32(jsonData.count))
        appendLE(0x4E4F534A) // "JSON"
        glb.append(jsonData)
        appendLE(UInt32(bin.count))
        appendLE(0x004E4942) // "BIN\0"
        glb.append(bin)

        do {
            try glb.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
